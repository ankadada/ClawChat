package com.anka.clawbot

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

internal fun MainActivity.handleNotificationScheduleMethod(
    call: MethodCall,
    result: MethodChannel.Result,
): Boolean {
    when (call.method) {
        "showAgentCompleteNotification" -> {
            val sessionId = call.argument<String>("sessionId") ?: "default"
            val sessionTitle = call.argument<String>("sessionTitle") ?: "ClawChat"
            val preview = call.argument<String>("preview")
                ?: call.argument<String>("summary")
                ?: ""
            AgentTaskService.showCompletionNotification(
                applicationContext,
                sessionId,
                sessionTitle,
                preview
            )
            result.success(true)
        }
        "syncScheduledTaskWakeup" -> {
            val nextRunAtMs = (call.argument<Number>("nextRunAtMs"))?.toLong()
            val taskTitle = call.argument<String>("taskTitle")
            val taskId = call.argument<String>("taskId")
            val ok = ScheduleWakeupScheduler.syncNextWakeup(
                applicationContext,
                nextRunAtMs,
                taskTitle,
                taskId,
            )
            result.success(ok)
        }
        "getNotificationStatus" -> {
            val granted = Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
                ContextCompat.checkSelfPermission(
                    this,
                    Manifest.permission.POST_NOTIFICATIONS,
                ) == PackageManager.PERMISSION_GRANTED
            val manager = getSystemService(NotificationManager::class.java)
            val notificationsEnabled = Build.VERSION.SDK_INT < Build.VERSION_CODES.N ||
                (manager?.areNotificationsEnabled() == true)
            var completionChannelEnabled = notificationsEnabled
            var completionChannelHigh = notificationsEnabled
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && manager != null) {
                val channel = manager.getNotificationChannel(MainActivity.AGENT_COMPLETE_CHANNEL_ID)
                if (channel != null) {
                    completionChannelEnabled =
                        notificationsEnabled && channel.importance != NotificationManager.IMPORTANCE_NONE
                    completionChannelHigh =
                        completionChannelEnabled && channel.importance >= NotificationManager.IMPORTANCE_HIGH
                }
            }
            result.success(
                mapOf(
                    "granted" to granted,
                    "notificationsEnabled" to notificationsEnabled,
                    "completionChannelEnabled" to completionChannelEnabled,
                    "completionChannelHigh" to completionChannelHigh,
                    "canScheduleExactAlarms" to ScheduleWakeupScheduler.canScheduleExactAlarms(applicationContext),
                )
            )
        }
        "openNotificationSettings" -> {
            val openChannel = call.argument<Boolean>("openCompletionChannel") ?: false
            try {
                val needsRuntimeRequest =
                    !openChannel &&
                        Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                        ContextCompat.checkSelfPermission(
                            this,
                            Manifest.permission.POST_NOTIFICATIONS,
                        ) != PackageManager.PERMISSION_GRANTED &&
                        ActivityCompat.shouldShowRequestPermissionRationale(
                            this,
                            Manifest.permission.POST_NOTIFICATIONS,
                        )
                if (needsRuntimeRequest) {
                    requestNotificationPermission()
                } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    val intent = if (openChannel) {
                        Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS).apply {
                            putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                            putExtra(Settings.EXTRA_CHANNEL_ID, MainActivity.AGENT_COMPLETE_CHANNEL_ID)
                        }
                    } else {
                        Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                            putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                        }
                    }
                    startActivity(intent)
                } else {
                    startActivity(
                        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                            data = Uri.parse("package:$packageName")
                        }
                    )
                }
                result.success(true)
            } catch (_: Exception) {
                try {
                    startActivity(
                        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                            data = Uri.parse("package:$packageName")
                        }
                    )
                    result.success(true)
                } catch (e: Exception) {
                    result.error("NOTIFICATION_SETTINGS_ERROR", e.message, null)
                }
            }
        }
        "openExactAlarmSettings" -> {
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    val intent = Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM).apply {
                        data = Uri.parse("package:$packageName")
                    }
                    startActivity(intent)
                } else {
                    startActivity(
                        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                            data = Uri.parse("package:$packageName")
                        }
                    )
                }
                result.success(true)
            } catch (_: Exception) {
                try {
                    startActivity(
                        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                            data = Uri.parse("package:$packageName")
                        }
                    )
                    result.success(true)
                } catch (e: Exception) {
                    result.error("EXACT_ALARM_SETTINGS_ERROR", e.message, null)
                }
            }
        }
        "openAppDetailsSettings" -> {
            // One-tap permission fix from a chat tool result. Never
            // throws: a missing handler just leaves the text path.
            try {
                val intent = Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:$packageName")
                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                startActivity(intent)
                result.success(true)
            } catch (e: Exception) {
                result.success(false)
            }
        }
        "getNotificationDiagnostics" -> {
            result.success(LiveUpdateNotifier.inspectDiagnostics(applicationContext))
        }
        "sendTestNotification" -> {
            val channelKey = call.argument<String>("channelKey") ?: "completion"
            result.success(LiveUpdateNotifier.sendTestNotification(applicationContext, channelKey))
        }
        "openNotificationChannelSettings" -> {
            val channelId = call.argument<String>("channelId")
                ?.takeIf { it.isNotBlank() }
                ?: MainActivity.AGENT_COMPLETE_CHANNEL_ID
            try {
                val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS).apply {
                        putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                        putExtra(Settings.EXTRA_CHANNEL_ID, channelId)
                    }
                } else {
                    Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                        data = Uri.parse("package:$packageName")
                    }
                }
                startActivity(intent)
                result.success(true)
            } catch (_: Exception) {
                try {
                    startActivity(
                        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                            data = Uri.parse("package:$packageName")
                        }
                    )
                    result.success(true)
                } catch (e: Exception) {
                    result.error("CHANNEL_SETTINGS_ERROR", e.message, null)
                }
            }
        }
        "getHapticCapabilities" -> {
            result.success(HapticFeedbackEngine.getCapabilities(applicationContext).toMap())
        }
        "performHaptic" -> {
            val pattern = call.argument<String>("pattern")
            result.success(HapticFeedbackEngine.perform(applicationContext, pattern))
        }
        "getDevicePerformanceStatus" -> {
            result.success(DevicePerformanceHelper.getStatus(this))
        }
        "setRefreshRateMode" -> {
            val mode = call.argument<String>("mode")
            result.success(DevicePerformanceHelper.setRefreshRateMode(this, mode))
        }
        else -> return false
    }
    return true
}

internal fun MainActivity.requestNotificationPermission() {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS)
            != PackageManager.PERMISSION_GRANTED
        ) {
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                MainActivity.NOTIFICATION_PERMISSION_REQUEST
            )
        }
    }
}

/**
 * Creates every channel in [NotificationChannelCatalog.specs]. Android
 * freezes importance at creation time, so each spec is created exactly once
 * and later edits to a channel only apply to the fields it allows.
 */
internal fun MainActivity.createNotificationChannel() {
    createAgentCompleteNotificationChannel()
}

internal fun MainActivity.createAgentCompleteNotificationChannel() {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        val manager = getSystemService(NotificationManager::class.java)
        manager.deleteNotificationChannel("clawchat_agent_complete")
        NotificationChannelCatalog.specs.forEach { spec ->
            val channel = NotificationChannel(spec.id, spec.name, spec.importance).apply {
                description = spec.description
                if (spec.lockscreenPrivate) {
                    lockscreenVisibility = Notification.VISIBILITY_PRIVATE
                }
            }
            manager.createNotificationChannel(channel)
        }
    }
}

@Suppress("DEPRECATION")
internal fun MainActivity.showAgentCompleteNotification(preview: String) {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
        ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS)
        != PackageManager.PERMISSION_GRANTED
    ) {
        return
    }

    val launchIntent = Intent(applicationContext, MainActivity::class.java).apply {
        flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
    }
    val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_IMMUTABLE
        } else {
            0
        }
    val pendingIntent = PendingIntent.getActivity(
        this,
        0,
        launchIntent,
        pendingFlags
    )
    val text = preview.ifBlank { "点击查看回复" }
    val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        Notification.Builder(this, MainActivity.AGENT_COMPLETE_CHANNEL_ID)
    } else {
        Notification.Builder(this)
    }
    val notification = builder
        .setSmallIcon(R.mipmap.ic_launcher)
        .setContentTitle("AI 回复完成")
        .setContentText(text)
        .setStyle(Notification.BigTextStyle().bigText(text))
        .setContentIntent(pendingIntent)
        .setAutoCancel(true)
        .setPriority(Notification.PRIORITY_HIGH)
        .setDefaults(Notification.DEFAULT_ALL)
        .setVisibility(Notification.VISIBILITY_PRIVATE)
        .setPublicVersion(
            buildPublicNotification(
                this,
                MainActivity.AGENT_COMPLETE_CHANNEL_ID,
                NotificationPrivacy.completion()
            )
        )
        .build()

    val manager = getSystemService(NotificationManager::class.java)
    manager.notify(MainActivity.AGENT_COMPLETE_NOTIFICATION_ID, notification)
}

