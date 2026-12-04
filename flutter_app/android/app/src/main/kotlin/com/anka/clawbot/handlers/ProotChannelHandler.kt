package com.anka.clawbot

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

private val LARK_CLI_ENVIRONMENT_KEYS = setOf(
    "LARKSUITE_CLI_APP_ID",
    "LARKSUITE_CLI_APP_SECRET",
)

internal fun parseScopedLarkEnvironment(
    rawScope: Any?,
    rawEnvironment: Any?,
): MutableMap<String, String>? {
    val scopeEnabled = when (rawScope) {
        null, false -> false
        true -> true
        else -> return null
    }
    if (!scopeEnabled) {
        return if (rawEnvironment == null) mutableMapOf() else null
    }

    val map = rawEnvironment as? Map<*, *> ?: return null
    if (map.keys.filterIsInstance<String>().toSet() != LARK_CLI_ENVIRONMENT_KEYS) {
        return null
    }
    val values = mutableMapOf<String, String>()
    for ((key, value) in map) {
        if (key !is String || value !is String) return null
        values[key] = value
    }
    if (!validScopedLarkValue(values["LARKSUITE_CLI_APP_ID"], 256) ||
        !validScopedLarkValue(values["LARKSUITE_CLI_APP_SECRET"], 512)) {
        return null
    }
    return values
}

private fun validScopedLarkValue(value: String?, maxLength: Int): Boolean =
    value != null && value.isNotEmpty() && value.length <= maxLength &&
        value.none { it.code < 0x20 || it.code == 0x7f }

private val SKILL_ENV_NAME_REGEX = Regex("^[A-Za-z_][A-Za-z0-9_]*$")
private val PROTECTED_SKILL_ENV_KEYS = setOf(
    "HOME",
    "USER",
    "PATH",
    "SHELL",
    "TERM",
    "TMPDIR",
    "LANG",
    "COLUMNS",
    "LINES",
    "LD_LIBRARY_PATH",
    "PROOT_TMP_DIR",
    "PROOT_LOADER",
    "PROOT_LOADER_32",
    "OPENAI_API_KEY",
    "CODEX_API_KEY",
    "LARKSUITE_CLI_APP_ID",
    "LARKSUITE_CLI_APP_SECRET",
)

internal fun parseSkillEnvironment(
    rawEnvironment: Any?,
): MutableMap<String, String>? {
    if (rawEnvironment == null) return mutableMapOf()
    val map = rawEnvironment as? Map<*, *> ?: return null
    if (map.size > 20) return null
    val values = LinkedHashMap<String, String>(map.size)
    for ((key, value) in map) {
        if (key !is String || value !is String) return null
        if (key.length > 128 || !SKILL_ENV_NAME_REGEX.matches(key)) return null
        val upper = key.uppercase()
        if (PROTECTED_SKILL_ENV_KEYS.contains(upper) ||
            upper.startsWith("PROOT_") ||
            upper.startsWith("CLAWCHAT_")) {
            return null
        }
        if (!validScopedLarkValue(value, 8192)) return null
        values[key] = value
    }
    return values
}


internal fun MainActivity.handleProotMethod(
    call: MethodCall,
    result: MethodChannel.Result,
    nativeLibDir: String,
): Boolean {
    when (call.method) {
        "getArch" -> result.success(ArchUtils.getArch())
        "getAbiDir" -> result.success(ArchUtils.getAbiDir())
        "getNativeLibDir" -> result.success(nativeLibDir)
        "isBootstrapComplete" -> result.success(bootstrapManager.isBootstrapComplete())
        "getBootstrapStatus" -> result.success(bootstrapManager.getBootstrapStatus())
        "extractRootfs" -> {
            val tarPath = call.argument<String>("tarPath")
            if (tarPath != null) {
                Thread {
                    try {
                        bootstrapManager.extractRootfs(tarPath)
                        safeRunOnUiThread { result.success(true) }
                    } catch (e: Exception) {
                        safeRunOnUiThread { result.error("EXTRACT_ERROR", e.message, null) }
                    }
                }.start()
            } else {
                result.error("INVALID_ARGS", "tarPath required", null)
            }
        }
        "runInProot" -> {
            val command = call.argument<String>("command")
            val timeout = call.argument<Int>("timeout")?.toLong() ?: 900L
            val mountStorage = call.argument<Boolean>("mountStorage") ?: false
            val operationId = call.argument<String>("operationId")
            val continuationSessionId = call.argument<String>("continuationSessionId")
            val requireBackgroundContinuation =
                call.argument<Boolean>("requireBackgroundContinuation") ?: false
            val rawLarkCliCredentialScope =
                call.argument<Any?>("larkCliCredentialScope")
            val rawScopedEnvironment = call.argument<Any?>("scopedEnvironment")
            val rawSkillEnvironment = call.argument<Any?>("skillEnvironment")
            val scopedEnvironment = parseScopedLarkEnvironment(
                rawLarkCliCredentialScope,
                rawScopedEnvironment,
            )
            val skillEnvironment = parseSkillEnvironment(rawSkillEnvironment)
            if (command == null) {
                scopedEnvironment?.clear()
                skillEnvironment?.clear()
                result.error("INVALID_ARGS", "command required", null)
            } else if (scopedEnvironment == null) {
                skillEnvironment?.clear()
                result.error(
                    "PROOT_LARK_CREDENTIAL_SCOPE_INVALID",
                    "lark-cli credential scope unavailable: LARK_CREDENTIAL_SCOPE_INVALID",
                    mapOf("reason" to "LARK_CREDENTIAL_SCOPE_INVALID"),
                )
            } else if (skillEnvironment == null) {
                scopedEnvironment.clear()
                result.error(
                    "PROOT_SKILL_ENV_INVALID",
                    "skill environment scope invalid",
                    mapOf("reason" to "SKILL_ENV_INVALID"),
                )
            } else if (requireBackgroundContinuation &&
                (operationId.isNullOrBlank() || continuationSessionId.isNullOrBlank())) {
                scopedEnvironment.clear()
                skillEnvironment.clear()
                result.error(
                    "INVALID_ARGS",
                    "background continuation identity required",
                    null,
                )
            } else {
                val continuationKey = if (requireBackgroundContinuation) {
                    AgentTaskService.commandKey(continuationSessionId!!, operationId!!)
                } else {
                    null
                }
                val reservation = if (continuationKey != null) {
                    AgentTaskService.reserveCommand(
                        continuationKey.sessionId,
                        continuationKey.operationId,
                        timeout * 1000L,
                    )
                } else {
                    CommandReservationDecision(
                        CommandReserveOutcome.NEW,
                        CommandAdmissionReason.ADMITTED,
                    )
                }
                val reserveOutcome = reservation.outcome
                if (reserveOutcome != CommandReserveOutcome.NEW) {
                    scopedEnvironment.clear()
                    skillEnvironment.clear()
                    val reason = if (
                        reservation.admissionReason == CommandAdmissionReason.ADMITTED
                    ) {
                        "REGISTRY_${reserveOutcome.name}"
                    } else {
                        reservation.admissionReason.name
                    }
                    result.error(
                        "PROOT_${reserveOutcome.name}",
                        "command continuation not started: ${reserveOutcome.name} ($reason)",
                        null,
                    )
                    return true
                }
                Thread {
                    try {
                        if (continuationKey != null) {
                            val continuationReady =
                                AgentTaskService.startReservedCommandAndAwaitReady(
                                    applicationContext,
                                    continuationKey.sessionId,
                                    continuationKey.operationId,
                                )
                            if (!continuationReady) {
                                safeRunOnUiThread {
                                    result.error(
                                        "PROOT_SERVICE_NOT_READY",
                                        "command continuation not started: SERVICE_NOT_READY",
                                        mapOf(
                                            "reason" to
                                                CommandAdmissionReason.SERVICE_NOT_READY.name,
                                        ),
                                    )
                                }
                                return@Thread
                            }
                        }
                        val output = processManager.runInProotSync(
                            command,
                            timeout,
                            mountStorage,
                            operationId,
                            continuationKey,
                            scopedEnvironment,
                            skillEnvironment,
                        )
                        safeRunOnUiThread { result.success(output) }
                    } catch (e: Exception) {
                        safeRunOnUiThread { result.error("PROOT_ERROR", e.message, null) }
                    } finally {
                        if (continuationKey != null) {
                            AgentTaskService.finishCommand(
                                continuationKey.sessionId,
                                continuationKey.operationId,
                            )
                        }
                        scopedEnvironment.clear()
                        skillEnvironment.clear()
                    }
                }.start()
            }
        }
        "cancelProotOperation" -> {
            val operationId = call.argument<String>("operationId")
            val sessionId = call.argument<String>("sessionId")
            val requireBackgroundContinuation =
                call.argument<Boolean>("requireBackgroundContinuation") ?: false
            if (operationId.isNullOrBlank() ||
                (requireBackgroundContinuation && sessionId.isNullOrBlank())) {
                result.error("INVALID_ARGS", "command operation identity required", null)
            } else {
                if (requireBackgroundContinuation) {
                    val outcome = AgentTaskService.cancelCommand(sessionId!!, operationId)
                    result.success(
                        outcome == CommandRetireOutcome.RETIRED ||
                            outcome == CommandRetireOutcome.ALREADY_RETIRED
                    )
                } else {
                    processManager.cancelOperation(operationId)
                    result.success(true)
                }
            }
        }
        "startTerminalService" -> {
            try {
                TerminalSessionService.startHelper(applicationContext)
                result.success(true)
            } catch (e: Exception) {
                result.error("SERVICE_ERROR", e.message, null)
            }
        }
        "stopTerminalService" -> {
            val sessionId = call.argument<String>("sessionId")
            try {
                if (sessionId.isNullOrBlank()) {
                    TerminalSessionService.stopHelper(applicationContext)
                } else {
                    TerminalSessionService.stop(applicationContext, sessionId)
                }
                result.success(true)
            } catch (e: Exception) {
                result.error("SERVICE_ERROR", e.message, null)
            }
        }
        "startAgentService" -> {
            try {
                AgentTaskService.start(
                    applicationContext,
                    call.argument<String>("sessionId") ?: "default",
                    call.argument<String>("sessionTitle") ?: "ClawChat",
                    call.argument<String>("text") ?: "AI 正在执行任务..."
                )
                result.success(true)
            } catch (e: Exception) {
                result.error("SERVICE_ERROR", e.message, null)
            }
        }
        "updateAgentNotification" -> {
            try {
                AgentTaskService.updateNotification(
                    applicationContext,
                    call.argument<String>("sessionId") ?: "default",
                    call.argument<String>("sessionTitle") ?: "ClawChat",
                    call.argument<String>("status") ?: "thinking",
                    call.argument<String>("previewText") ?: "",
                    call.argument<String>("toolName"),
                )
                result.success(true)
            } catch (e: Exception) {
                result.error("SERVICE_ERROR", e.message, null)
            }
        }
        "showToolApprovalNotification" -> {
            val sessionId = call.argument<String>("sessionId")
            val sessionTitle = call.argument<String>("sessionTitle")
            val approvalId = call.argument<String>("approvalId")
            val toolName = call.argument<String>("toolName")
            val risk = call.argument<String>("risk")
            val detail = call.argument<String>("detail")
            if (sessionId.isNullOrBlank() || approvalId.isNullOrBlank() ||
                toolName.isNullOrBlank() || risk.isNullOrBlank()) {
                result.error("INVALID_ARGS", "approval metadata required", null)
            } else {
                val shown = AgentTaskService.showToolApproval(
                    applicationContext,
                    sessionId,
                    sessionTitle ?: "ClawChat",
                    approvalId,
                    toolName,
                    risk,
                    detail
                )
                result.success(shown)
            }
        }
        "clearToolApprovalNotification" -> {
            val sessionId = call.argument<String>("sessionId")
            val approvalId = call.argument<String>("approvalId")
            if (sessionId.isNullOrBlank() || approvalId.isNullOrBlank()) {
                result.error("INVALID_ARGS", "approval identity required", null)
            } else {
                AgentTaskService.clearToolApproval(
                    sessionId,
                    approvalId
                )
                result.success(true)
            }
        }
        "stopAgentService" -> {
            try {
                AgentTaskService.stop(applicationContext)
                result.success(true)
            } catch (e: Exception) {
                result.error("SERVICE_ERROR", e.message, null)
            }
        }
        "stopAgentServiceForSession" -> {
            try {
                val sessionId = call.argument<String>("sessionId")
                if (sessionId.isNullOrBlank()) {
                    result.error("INVALID_ARGS", "sessionId required", null)
                } else {
                    AgentTaskService.stopSession(applicationContext, sessionId)
                    result.success(true)
                }
            } catch (e: Exception) {
                result.error("SERVICE_ERROR", e.message, null)
            }
        }
        "requestBatteryOptimization" -> {
            try {
                val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                    data = Uri.parse("package:${packageName}")
                }
                startActivity(intent)
                result.success(true)
            } catch (_: Exception) {
                try {
                    startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                    result.success(true)
                } catch (e: Exception) {
                    result.error("BATTERY_ERROR", e.message, null)
                }
            }
        }
        "isBatteryOptimized" -> {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            result.success(!pm.isIgnoringBatteryOptimizations(packageName))
        }
        "getBatteryStatus" -> {
            try {
                val batteryIntent = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
                if (batteryIntent == null) {
                    result.error("BATTERY_ERROR", "Battery status unavailable", null)
                    return true
                }
                val level = batteryIntent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
                val scale = batteryIntent.getIntExtra(BatteryManager.EXTRA_SCALE, -1)
                val temperature = batteryIntent.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, -1)
                val voltage = batteryIntent.getIntExtra(BatteryManager.EXTRA_VOLTAGE, -1)
                val status = batteryIntent.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
                val plugged = batteryIntent.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0)
                val percentage = if (level >= 0 && scale > 0) ((level * 100f) / scale).toInt() else -1
                val statusText = when (status) {
                    BatteryManager.BATTERY_STATUS_CHARGING -> "CHARGING"
                    BatteryManager.BATTERY_STATUS_DISCHARGING -> "DISCHARGING"
                    BatteryManager.BATTERY_STATUS_FULL -> "FULL"
                    BatteryManager.BATTERY_STATUS_NOT_CHARGING -> "NOT_CHARGING"
                    else -> "UNKNOWN"
                }
                val pluggedText = when {
                    (plugged and BatteryManager.BATTERY_PLUGGED_AC) != 0 -> "AC"
                    (plugged and BatteryManager.BATTERY_PLUGGED_USB) != 0 -> "USB"
                    (plugged and BatteryManager.BATTERY_PLUGGED_WIRELESS) != 0 -> "WIRELESS"
                    else -> "UNPLUGGED"
                }
                val data = hashMapOf<String, Any>(
                    "percentage" to percentage, "level" to level, "scale" to scale,
                    "status" to statusText, "plugged" to pluggedText,
                    "isCharging" to (status == BatteryManager.BATTERY_STATUS_CHARGING || status == BatteryManager.BATTERY_STATUS_FULL),
                    "temperatureC" to if (temperature >= 0) temperature / 10.0 else -1.0,
                    "voltageMv" to voltage,
                )
                result.success(data)
            } catch (e: Exception) {
                result.error("BATTERY_ERROR", e.message, null)
            }
        }
        "setupDirs" -> {
            Thread {
                try {
                    bootstrapManager.setupDirectories()
                    safeRunOnUiThread { result.success(true) }
                } catch (e: Exception) {
                    safeRunOnUiThread { result.error("SETUP_ERROR", e.message, null) }
                }
            }.start()
        }
        "writeResolv" -> {
            Thread {
                try {
                    bootstrapManager.writeResolvConf()
                    safeRunOnUiThread { result.success(true) }
                } catch (e: Exception) {
                    safeRunOnUiThread { result.error("RESOLV_ERROR", e.message, null) }
                }
            }.start()
        }
        "startSetupService" -> {
            try {
                SetupService.start(applicationContext)
                result.success(true)
            } catch (e: Exception) {
                result.error("SERVICE_ERROR", e.message, null)
            }
        }
        "updateSetupNotification" -> {
            val text = call.argument<String>("text")
            val progress = call.argument<Int>("progress") ?: -1
            if (text != null) {
                SetupService.updateNotification(text, progress)
                result.success(true)
            } else {
                result.error("INVALID_ARGS", "text required", null)
            }
        }
        "stopSetupService" -> {
            try {
                SetupService.stop(applicationContext)
                result.success(true)
            } catch (e: Exception) {
                result.error("SERVICE_ERROR", e.message, null)
            }
        }
        "requestStoragePermission" -> {
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    if (!Environment.isExternalStorageManager()) {
                        val intent = Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION)
                        startActivity(intent)
                    }
                } else {
                    ActivityCompat.requestPermissions(
                        this,
                        arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE, Manifest.permission.WRITE_EXTERNAL_STORAGE),
                        MainActivity.STORAGE_PERMISSION_REQUEST
                    )
                }
                result.success(true)
            } catch (e: Exception) {
                result.error("STORAGE_ERROR", e.message, null)
            }
        }
        "hasStoragePermission" -> {
            val hasPermission = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                Environment.isExternalStorageManager()
            } else {
                ContextCompat.checkSelfPermission(this, Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
            }
            result.success(hasPermission)
        }
        else -> return false
    }
    return true
}
