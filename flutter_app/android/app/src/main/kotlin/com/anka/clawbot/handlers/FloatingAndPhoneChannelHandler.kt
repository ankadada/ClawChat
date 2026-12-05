package com.anka.clawbot

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

internal fun MainActivity.handleFloatingAndPhoneMethod(
    call: MethodCall,
    result: MethodChannel.Result,
): Boolean {
    when (call.method) {
        "phoneIntent" -> {
            val action = call.argument<String>("action")
            @Suppress("UNCHECKED_CAST")
            val params = (call.argument<Map<String, Any?>>("params") ?: emptyMap())
            val allowed = call.argument<Boolean>("allowed") ?: false
            if (action == null) {
                result.error("INVALID_ARGS", "action required", null)
            } else if (action in setOf("callPhone", "sendSms") && !allowed) {
                result.error("DISABLED", "Action $action is disabled by user setting", null)
            } else if (action in setOf("listCalendarEvents", "listContacts", "insertCalendarEvent", "sendSms", "listSms", "getSms", "listInstalledApps", "listNotifications", "launchApp", "playMusic", "readClipboard", "writeClipboard")) {
                // Content provider / package queries run off the main thread
                Thread {
                    try {
                        val data = phoneIntentManager.dispatch(action, params)
                        safeRunOnUiThread { result.success(data) }
                    } catch (e: Exception) {
                        safeRunOnUiThread { result.error("PHONE_INTENT_ERROR", e.message, null) }
                    }
                }.start()
            } else {
                try {
                    result.success(phoneIntentManager.dispatch(action, params))
                } catch (e: Exception) {
                    result.error("PHONE_INTENT_ERROR", e.message, null)
                }
            }
        }
        "isAccessibilityServiceEnabled" -> {
            result.success(ClawAccessibilityService.isRunning())
        }
        "openAccessibilitySettings" -> {
            try {
                val intent = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                startActivity(intent)
                result.success(true)
            } catch (e: Exception) {
                result.error("ACCESSIBILITY_SETTINGS_ERROR", e.message, null)
            }
        }
        "accessibilityAction" -> {
            val action = call.argument<String>("action")
            @Suppress("UNCHECKED_CAST")
            val params = (call.argument<Map<String, Any?>>("params") ?: emptyMap())
            if (action.isNullOrBlank()) {
                result.error("INVALID_ARGS", "action required", null)
            } else {
                // Run off main thread so gesture callbacks can settle on main looper.
                Thread {
                    val data = ClawAccessibilityService.dispatch(action, params)
                    safeRunOnUiThread { result.success(data) }
                }.apply { isDaemon = true }.start()
            }
        }
        "hasOverlayPermission" -> {
            result.success(FloatingAssistService.hasOverlayPermission(applicationContext))
        }
        "openOverlayPermissionSettings" -> {
            try {
                val intent = Intent(
                    Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                    Uri.parse("package:$packageName")
                ).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                try {
                    startActivity(intent)
                } catch (_: Exception) {
                    val fallback = Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    startActivity(fallback)
                }
                result.success(true)
            } catch (e: Exception) {
                result.error("OVERLAY_SETTINGS_ERROR", e.message, null)
            }
        }
        "startFloatingAssist" -> {
            val themeMode = call.argument<String>("themeMode") ?: "system"
            val themeAccent = call.argument<String>("themeAccent") ?: "mist_blue"
            val modelLabel = call.argument<String>("modelLabel") ?: ""
            val started = FloatingAssistService.start(
                applicationContext,
                themeMode = themeMode,
                themeAccent = themeAccent,
                modelLabel = modelLabel,
            )
            if (started) {
                FloatingAssistService.setHostAppForeground(activityResumed)
            }
            result.success(started)
        }
        "stopFloatingAssist" -> {
            FloatingAssistService.stop(applicationContext)
            result.success(true)
        }
        "isFloatingAssistRunning" -> {
            result.success(FloatingAssistService.isRunning())
        }
        "updateFloatingAssistAppearance" -> {
            FloatingAssistService.updateAppearance(
                themeMode = call.argument<String>("themeMode"),
                themeAccent = call.argument<String>("themeAccent"),
                modelLabel = call.argument<String>("modelLabel"),
            )
            result.success(true)
        }
        "pushFloatingAssistEvent" -> {
            val requestId = call.argument<String>("requestId") ?: ""
            val type = call.argument<String>("type") ?: ""
            val text = call.argument<String>("text") ?: ""
            val modelLabel = call.argument<String>("modelLabel")
            result.success(
                FloatingAssistService.pushStreamEvent(
                    requestId = requestId,
                    type = type,
                    text = text,
                    modelLabel = modelLabel,
                )
            )
        }
        "consumePendingFloatingPayload" -> {
            result.success(pendingFloatingPayload)
            pendingFloatingPayload = null
        }
        else -> return false
    }
    return true
}
