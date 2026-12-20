package com.anka.clawbot

import android.Manifest
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import io.flutter.plugin.common.MethodChannel
import androidx.core.content.ContextCompat
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit

internal data class CommandReservationDecision(
    val outcome: CommandReserveOutcome,
    val admissionReason: CommandAdmissionReason,
)

internal fun reserveAgentCommand(
    coordinator: CommandCleanupCoordinator?,
    registry: CommandContinuationRegistry,
    key: CommandOwnerKey,
    timeoutMs: Long,
): CommandReservationDecision {
    val admission = coordinator?.admissionReason(key.owner, key.sessionId)
        ?: CommandAdmissionReason.COORDINATOR_UNAVAILABLE
    if (admission != CommandAdmissionReason.ADMITTED) {
        return CommandReservationDecision(CommandReserveOutcome.RETRYABLE_UNKNOWN, admission)
    }
    return CommandReservationDecision(registry.reserve(key, timeoutMs), admission)
}

class AgentTaskService : Service() {
    companion object {
        private const val SUMMARY_NOTIFICATION_ID = 9999
        private const val AGENT_GROUP_KEY = "com.anka.clawbot.AGENT_GROUP"
        private const val EXTRA_TEXT = "text"
        private const val EXTRA_SESSION_ID = "sessionId"
        private const val EXTRA_SESSION_TITLE = "sessionTitle"
        private const val EXTRA_STATUS = "status"
        private const val EXTRA_PREVIEW = "previewText"
        private const val EXTRA_TOOL_NAME = "toolName"
        private const val EXTRA_APPROVAL_ID = "approvalId"
        private const val EXTRA_APPROVAL_RISK = "approvalRisk"
        private const val EXTRA_APPROVAL_DETAIL = "approvalDetail"
        private const val EXTRA_APPROVED = "approved"
        private const val EXTRA_COMMAND_OPERATION_ID = "commandOperationId"
        private const val EXTRA_COMMAND_READY_REQUEST_ID = "commandReadyRequestId"
        private const val ACTION_UPDATE = "com.anka.clawbot.agent.UPDATE"
        private const val ACTION_STOP_AGENT = "com.anka.clawbot.agent.STOP"
        private const val ACTION_TOOL_APPROVAL_UPDATE = "com.anka.clawbot.agent.APPROVAL_UPDATE"
        private const val ACTION_TOOL_APPROVAL_DECISION = "com.anka.clawbot.agent.APPROVAL_DECISION"
        private const val DEFAULT_TEXT = "机器正在执行任务..."
        private const val DEFAULT_STATUS = "thinking"
        private const val WAKE_LOCK_TIMEOUT_MS = 60 * 60 * 1000L
        private const val WAKE_LOCK_RENEWAL_MS = 55 * 60 * 1000L
        private const val NOTIFICATION_THROTTLE_MS = 500L
        private const val APPROVAL_DELIVERY_TIMEOUT_MS = 5_000L
        private const val COMMAND_READY_TIMEOUT_SECONDS = 5L
        private const val COMMAND_DISPOSAL_RETRY_MS = 500L
        private const val COMMAND_CLEANUP_WAKE_LOCK_MS = 60_000L
        // This caps the caller-requested command runtime; it is not an orphan
        // grace period. Normal commands use BashTool's 120-second default.
        private const val MAX_REQUESTED_COMMAND_RUNTIME_MS = 12 * 60 * 60 * 1000L

        var isRunning = false
            private set

        @Volatile
        private var instance: AgentTaskService? = null
        private val commandContinuations get() = NativeCommandContinuationOwner.registry
        @Volatile
        private var cleanupCoordinator: CommandCleanupCoordinator? = null

        internal fun initializeCleanupCoordinator(coordinator: CommandCleanupCoordinator?) {
            cleanupCoordinator = coordinator
        }
        private val commandReadiness =
            ConcurrentHashMap<String, CompletableFuture<Boolean>>()
        private val callbackOwnership =
            ToolApprovalCallbackOwnership<MethodChannel>()

        fun attachCallbackChannel(channel: MethodChannel): Long {
            val attachment = callbackOwnership.attach(channel)
            val invalidated = attachment.invalidatedGeneration
            if (invalidated != null) {
                instance?.invalidateCallbackOwner(invalidated)
            }
            return attachment.owner.generation
        }

        fun detachCallbackChannel(channel: MethodChannel, generation: Long) {
            val invalidated = callbackOwnership.detach(channel, generation) ?: return
            instance?.invalidateCallbackOwner(invalidated)
        }

        fun dispatchScheduledTasksDue(): Boolean {
            val channel = callbackOwnership.current?.value ?: return false
            Handler(Looper.getMainLooper()).post {
                try {
                    channel.invokeMethod("scheduledTasksDue", null)
                } catch (_: Exception) {
                }
            }
            return true
        }

        fun start(
            context: Context,
            sessionId: String,
            sessionTitle: String,
            text: String = DEFAULT_TEXT
        ) {
            val intent = Intent(context, AgentTaskService::class.java).apply {
                putExtra(EXTRA_SESSION_ID, sessionId.ifBlank { "default" })
                putExtra(EXTRA_SESSION_TITLE, sessionTitle.ifBlank { "ClawChat" })
                putExtra(EXTRA_TEXT, text.ifBlank { DEFAULT_TEXT })
                putExtra(EXTRA_STATUS, DEFAULT_STATUS)
            }
            startServiceCompat(context, intent)
        }

        fun stop(context: Context) {
            val service = instance
            if (service != null) {
                service.retireAllBaseSessions()
            } else if (commandContinuations.activeCount(CommandContinuationOwner.AGENT_BASH) == 0) {
                context.stopService(Intent(context, AgentTaskService::class.java))
            }
        }

        fun updateNotification(
            context: Context,
            sessionId: String,
            sessionTitle: String,
            status: String,
            previewText: String,
            toolName: String?,
        ) {
            val service = instance
            if (service != null) {
                service.updateAgentSessionState(
                    sessionId,
                    sessionTitle,
                    status,
                    previewText,
                    toolName,
                )
                return
            }
            val intent = Intent(context, AgentTaskService::class.java).apply {
                action = ACTION_UPDATE
                putExtra(EXTRA_SESSION_ID, sessionId.ifBlank { "default" })
                putExtra(EXTRA_SESSION_TITLE, sessionTitle.ifBlank { "ClawChat" })
                putExtra(EXTRA_STATUS, status)
                putExtra(EXTRA_PREVIEW, previewText)
                putExtra(EXTRA_TOOL_NAME, toolName)
            }
            startServiceCompat(context, intent)
        }

        fun stopSession(context: Context, sessionId: String) {
            val service = instance
            if (service != null) {
                service.retireBaseSession(sessionId)
                return
            }
            val manager = context.getSystemService(NotificationManager::class.java)
            manager.cancel(notificationIdFor(sessionId))
            manager.cancel(SUMMARY_NOTIFICATION_ID)
        }

        internal fun reserveCommand(
            sessionId: String,
            operationId: String,
            timeoutMs: Long,
        ): CommandReservationDecision {
            return reserveAgentCommand(
                cleanupCoordinator,
                commandContinuations,
                commandKey(sessionId, operationId),
                timeoutMs.coerceIn(1L, MAX_REQUESTED_COMMAND_RUNTIME_MS),
            )
        }

        internal fun startReservedCommandAndAwaitReady(
            context: Context,
            sessionId: String,
            operationId: String,
        ): Boolean {
            val key = commandKey(sessionId, operationId)
            if (!commandContinuations.isActive(key)) return false
            val requestId = UUID.randomUUID().toString()
            val ready = CompletableFuture<Boolean>()
            commandReadiness[requestId] = ready
            val intent = Intent(context, AgentTaskService::class.java).apply {
                putExtra(EXTRA_SESSION_ID, key.sessionId)
                putExtra(EXTRA_SESSION_TITLE, "ClawChat")
                putExtra(EXTRA_TEXT, "命令仍在运行...")
                putExtra(EXTRA_STATUS, "tooling")
                putExtra(EXTRA_TOOL_NAME, "bash")
                putExtra(EXTRA_COMMAND_OPERATION_ID, key.operationId)
                putExtra(EXTRA_COMMAND_READY_REQUEST_ID, requestId)
            }
            try {
                startServiceCompat(context, intent)
                val established = ready.get(COMMAND_READY_TIMEOUT_SECONDS, TimeUnit.SECONDS) == true
                if (!established) cancelCommand(sessionId, operationId)
                return established
            } catch (e: Exception) {
                cancelCommand(sessionId, operationId)
                Log.w("ClawChat", "Agent command foreground continuation failed", e)
                return false
            } finally {
                commandReadiness.remove(requestId)
            }
        }

        internal fun finishCommand(
            sessionId: String,
            operationId: String,
        ): CommandRetireOutcome {
            val retired = commandContinuations.finish(commandKey(sessionId, operationId))
            if (retired.outcome == CommandRetireOutcome.RETIRED ||
                retired.outcome == CommandRetireOutcome.ALREADY_RETIRED) {
                cleanupCoordinator?.complete(retired.key)
                instance?.onCommandKeyRetired(retired.key)
            } else if (retired.outcome == CommandRetireOutcome.RETRYABLE_UNKNOWN) {
                cleanupCoordinator?.requestCleanup(retired.key)
                instance?.scheduleCommandDisposalRetry()
            }
            return retired.outcome
        }

        internal fun cancelCommand(
            sessionId: String,
            operationId: String,
        ): CommandRetireOutcome {
            val key = commandKey(sessionId, operationId)
            val retired = commandContinuations.cancel(
                key,
                beforeSignal = { cleanupCoordinator?.requestCleanup(key) == true },
            )
            if (retired.outcome == CommandRetireOutcome.RETIRED ||
                retired.outcome == CommandRetireOutcome.ALREADY_RETIRED) {
                cleanupCoordinator?.complete(retired.key)
                instance?.onCommandKeyRetired(retired.key)
            } else if (retired.outcome == CommandRetireOutcome.RETRYABLE_UNKNOWN) {
                cleanupCoordinator?.requestCleanup(retired.key)
                instance?.scheduleCommandDisposalRetry()
            }
            return retired.outcome
        }

        internal fun commandKey(sessionId: String, operationId: String) =
            CommandOwnerKey(CommandContinuationOwner.AGENT_BASH, sessionId, operationId)

        internal fun coordinator(): CommandCleanupCoordinator? = cleanupCoordinator

        internal fun onCoordinatorCleanup(key: CommandOwnerKey) {
            instance?.onCommandKeyRetired(key)
        }

        private fun completeCommandReadiness(requestId: String?, ready: Boolean) {
            if (requestId == null) return
            commandReadiness.remove(requestId)?.complete(ready)
        }

        fun showToolApproval(
            context: Context,
            sessionId: String,
            sessionTitle: String,
            approvalId: String,
            toolName: String,
            risk: String,
            detail: String? = null
        ): Boolean {
            if (!canShowApprovalNotification(context)) return false
            val service = instance
            if (service != null) {
                service.showToolApproval(
                    sessionId,
                    sessionTitle,
                    approvalId,
                    toolName,
                    risk,
                    detail
                )
                return true
            }
            val intent = Intent(context, AgentTaskService::class.java).apply {
                action = ACTION_TOOL_APPROVAL_UPDATE
                putExtra(EXTRA_SESSION_ID, sessionId)
                putExtra(EXTRA_SESSION_TITLE, sessionTitle)
                putExtra(EXTRA_APPROVAL_ID, approvalId)
                putExtra(EXTRA_TOOL_NAME, toolName)
                putExtra(EXTRA_APPROVAL_RISK, risk)
                putExtra(EXTRA_APPROVAL_DETAIL, detail)
                putExtra(EXTRA_STATUS, "tooling")
            }
            startServiceCompat(context, intent)
            return true
        }

        private fun canShowApprovalNotification(context: Context): Boolean {
            val permissionGranted = Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
                ContextCompat.checkSelfPermission(
                    context,
                    Manifest.permission.POST_NOTIFICATIONS
                ) == PackageManager.PERMISSION_GRANTED
            val manager = context.getSystemService(NotificationManager::class.java)
            val notificationsEnabled = Build.VERSION.SDK_INT < Build.VERSION_CODES.N ||
                manager.areNotificationsEnabled()
            val channel = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                manager.getNotificationChannel(NotificationChannelCatalog.approval.id)
            } else {
                null
            }
            return ToolApprovalNotificationCapability.isVisible(
                permissionGranted = permissionGranted,
                notificationsEnabled = notificationsEnabled,
                channelExists = Build.VERSION.SDK_INT < Build.VERSION_CODES.O || channel != null,
                channelEnabled = Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                    channel?.importance != NotificationManager.IMPORTANCE_NONE
            )
        }

        fun clearToolApproval(sessionId: String, approvalId: String) {
            instance?.clearToolApproval(sessionId, approvalId)
        }

        @Suppress("DEPRECATION")
        fun showCompletionNotification(
            context: Context,
            sessionId: String,
            sessionTitle: String,
            summary: String,
        ) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS)
                != PackageManager.PERMISSION_GRANTED
            ) return
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            val launchIntent = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
                putExtra("navigateToSession", sessionId)
            }
            val notifId = completionNotificationIdFor(sessionId)
            val pendingIntent = PendingIntent.getActivity(
                context, notifId, launchIntent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            val text = summary.ifBlank { "点击查看回复" }
            val isError = LiveUpdateNotifier.isErrorSummary(text)
            val channelId = if (isError) NotificationChannelSpec.FAILURE_ID else MainActivity.AGENT_COMPLETE_CHANNEL_ID
            val titleSuffix = if (isError) "任务出错" else if (sessionId == "__clawchat_app_update__") "下载完成" else "回复已完成"
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) Notification.Builder(context, channelId)
            else Notification.Builder(context)
            val publicCopy = if (isError) NotificationPrivacy.sessionStatus("error") else NotificationPrivacy.completion()
            builder.setSmallIcon(R.mipmap.ic_launcher)
                .setContentTitle("${sessionTitle.ifBlank { "ClawChat" }} · $titleSuffix")
                .setContentText(text).setStyle(Notification.BigTextStyle().bigText(text))
                .setContentIntent(pendingIntent).setAutoCancel(true)
                .setPriority(Notification.PRIORITY_HIGH).setDefaults(Notification.DEFAULT_ALL)
                .setVisibility(Notification.VISIBILITY_PRIVATE)
                .setPublicVersion(buildPublicNotification(context, channelId, publicCopy))
            LiveUpdateNotifier.decorateResultBuilder(
                builder, LiveUpdatePayload(sessionId, sessionTitle, if (isError) "error" else "complete", text)
            )
            manager.notify(notifId, builder.build())
            instance?.holdTerminalLiveUpdate(sessionId, isError)
        }

        private fun startServiceCompat(context: Context, intent: Intent) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) context.startForegroundService(intent)
            else context.startService(intent)
        }

        internal fun requestStopFromNotification(sessionId: String?) {
            callbackOwnership.current?.value?.invokeMethod(
                "onAgentStopRequested", sessionId?.let { mapOf("sessionId" to it) }
            )
        }

        private fun notificationIdFor(sessionId: String): Int = AgentNotificationIds.session(sessionId)
        private fun completionNotificationIdFor(sessionId: String): Int = AgentNotificationIds.completion(sessionId)
    }

    private data class AgentSessionNotification(
        val sessionId: String,
        var sessionTitle: String,
        var status: String,
        var preview: String,
        var toolName: String?,
        val notificationId: Int,
        var approval: ToolApprovalNotificationState? = null
    )

    private var wakeLock: PowerManager.WakeLock? = null
    private var retiringNormally = false
    private val activeSessions = mutableMapOf<String, AgentSessionNotification>()
    private var foregroundSessionId: String? = null
    private val retiredBaseSessions = mutableSetOf<String>()
    private val commandOnlySessions = mutableSetOf<String>()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val wakeLockHandler = Handler(Looper.getMainLooper())
    private val pendingNotificationSessionIds = mutableSetOf<String>()
    private var lastNotificationUpdateMs = 0L
    private var notificationUpdateScheduled = false
    private val expireCommandContinuations = Runnable {
        commandContinuations.expire(
            CommandContinuationOwner.AGENT_BASH,
            beforeSignal = { key, _ -> cleanupCoordinator?.requestCleanup(key) == true },
        )
            .forEach(::onCommandKeyRetired)
        commandContinuations.retryPending(CommandContinuationOwner.AGENT_BASH)
            .forEach(::onCommandKeyRetired)
        if (commandContinuations.hasPendingRetirement(CommandContinuationOwner.AGENT_BASH)) {
            scheduleCommandDisposalRetry()
        } else {
            scheduleNextCommandTimeout()
        }
    }
    private val renewWakeLock = object : Runnable {
        override fun run() {
            if (!isRunning || !hasWakeLockJustification()) {
                releaseWakeLock()
                return
            }
            acquireWakeLock()
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        cleanupCoordinator = cleanupCoordinator ?: runCatching {
            CommandCleanupCoordinatorProvider.get(applicationContext)
        }.getOrNull()
        instance = this
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent == null) {
            clearAllSessionNotifications()
            stopSelf()
            return START_NOT_STICKY
        }
        retiringNormally = false
        if (intent?.action == ACTION_STOP_AGENT) {
            val sessionId = intent.getStringExtra(EXTRA_SESSION_ID)
            if (!sessionId.isNullOrBlank()) {
                commandContinuations.cancelSession(
                    CommandContinuationOwner.AGENT_BASH,
                    sessionId,
                    beforeSignal = { key, _ ->
                        cleanupCoordinator?.requestCleanup(key) == true
                    },
                ).forEach(::onCommandKeyRetired)
                commandContinuations.activeKeys(CommandContinuationOwner.AGENT_BASH)
                    .filter { it.sessionId == sessionId }
                    .forEach {
                        cleanupCoordinator?.requestCleanup(it)
                    }
                if (commandContinuations.hasSession(
                        CommandContinuationOwner.AGENT_BASH,
                        sessionId,
                    )) {
                    scheduleCommandDisposalRetry()
                } else {
                    removeSessionNotification(sessionId)
                }
            }
            requestStopFromNotification(sessionId)
            mainHandler.postDelayed({
                if (!hasActiveForegroundLeases()) stopSelfNormally()
            }, 1000)
            return START_NOT_STICKY
        }
        if (intent?.action?.startsWith(ACTION_TOOL_APPROVAL_DECISION) == true) {
            handleToolApprovalDecision(intent)
            return START_NOT_STICKY
        }

        val fallbackText = intent?.getStringExtra(EXTRA_TEXT)?.takeIf { it.isNotBlank() }
            ?: DEFAULT_TEXT
        val sessionId = intent?.getStringExtra(EXTRA_SESSION_ID)?.takeIf { it.isNotBlank() }
            ?: "default"
        val sessionTitle = intent?.getStringExtra(EXTRA_SESSION_TITLE)?.takeIf { it.isNotBlank() }
            ?: "ClawChat"
        val status = intent?.getStringExtra(EXTRA_STATUS) ?: statusFromText(fallbackText)
        val preview = intent?.getStringExtra(EXTRA_PREVIEW) ?: ""
        val toolName = intent?.getStringExtra(EXTRA_TOOL_NAME)?.takeIf { it.isNotBlank() }
        val commandOperationId = intent.getStringExtra(EXTRA_COMMAND_OPERATION_ID)
        val commandReadyRequestId = intent.getStringExtra(EXTRA_COMMAND_READY_REQUEST_ID)
        if (commandOperationId == null) {
            commandOnlySessions.remove(sessionId)
        } else if (!activeSessions.containsKey(sessionId)) {
            commandOnlySessions.add(sessionId)
        }
        val state = upsertAgentSessionState(sessionId, sessionTitle, status, preview, toolName)
        if (intent?.action == ACTION_TOOL_APPROVAL_UPDATE) {
            val approvalId = intent.getStringExtra(EXTRA_APPROVAL_ID)
            val approvalRisk = intent.getStringExtra(EXTRA_APPROVAL_RISK)
            val approvalDetail = intent.getStringExtra(EXTRA_APPROVAL_DETAIL)
            if (!approvalId.isNullOrBlank() && !toolName.isNullOrBlank() && !approvalRisk.isNullOrBlank()) {
                state.approval = ToolApprovalNotificationState(
                    sessionId = state.sessionId,
                    approvalId = approvalId,
                    toolName = toolName,
                    risk = approvalRisk,
                    detail = approvalDetail
                )
            }
        }

        return try {
            if (!isRunning || foregroundSessionId == null) {
                foregroundSessionId = state.sessionId
                startForeground(state.notificationId, buildNotification(state))
            } else {
                val manager = getSystemService(NotificationManager::class.java)
                manager.notify(state.notificationId, buildNotification(state))
            }
            isRunning = hasActiveForegroundLeases()
            if (hasWakeLockJustification()) {
                acquireWakeLock()
            } else {
                releaseWakeLock()
            }
            val commandReady = commandOperationId == null ||
                (wakeLock?.isHeld == true &&
                    canShowApprovalNotification(this) &&
                    commandContinuations.isActive(
                        commandKey(sessionId, commandOperationId)
                    ))
            completeCommandReadiness(commandReadyRequestId, commandReady)
            if (!commandReady && commandOperationId != null) {
                cancelCommand(sessionId, commandOperationId)
                if (commandOnlySessions.remove(sessionId)) {
                    removeSessionNotification(sessionId)
                }
            }
            if (commandContinuations.hasPendingRetirement(
                    CommandContinuationOwner.AGENT_BASH
                )) {
                scheduleCommandDisposalRetry()
            } else {
                scheduleNextCommandTimeout()
            }
            updateSummaryNotification()
            START_NOT_STICKY
        } catch (e: Exception) {
            if (commandOperationId != null) {
                cancelCommand(sessionId, commandOperationId)
            }
            completeCommandReadiness(commandReadyRequestId, false)
            Log.e("ClawChat", "Unable to establish agent foreground continuation", e)
            retireBaseSession(sessionId)
            START_NOT_STICKY
        }
    }

    override fun onDestroy() {
        val pendingCleanup = if (!retiringNormally) {
            val before = commandContinuations.activeKeys(CommandContinuationOwner.AGENT_BASH)
            commandContinuations.destroyOwner(
                CommandContinuationOwner.AGENT_BASH,
                beforeSignal = { key, _ -> cleanupCoordinator?.requestCleanup(key) == true },
            )
            val pending = commandContinuations.activeKeys(CommandContinuationOwner.AGENT_BASH)
            for (key in before) {
                if (key in pending) {
                    cleanupCoordinator?.requestCleanup(key)
                } else {
                    cleanupCoordinator?.complete(key)
                }
            }
            pending
        } else {
            emptyList()
        }
        clearAllSessionNotifications()
        LiveUpdateNotifier.clearAllHolds()
        isRunning = false
        instance = null
        mainHandler.removeCallbacksAndMessages(null)
        mainHandler.removeCallbacks(expireCommandContinuations)
        wakeLockHandler.removeCallbacks(renewWakeLock)
        releaseWakeLock()
        restartPendingCommandCleanup(pendingCleanup)
        super.onDestroy()
    }

    private fun restartPendingCommandCleanup(keys: List<CommandOwnerKey>) {
        for (key in keys) {
            val intent = Intent(applicationContext, AgentTaskService::class.java).apply {
                putExtra(EXTRA_SESSION_ID, key.sessionId)
                putExtra(EXTRA_SESSION_TITLE, "ClawChat")
                putExtra(EXTRA_TEXT, "命令清理中...")
                putExtra(EXTRA_STATUS, "tooling")
                putExtra(EXTRA_TOOL_NAME, "bash")
                putExtra(EXTRA_COMMAND_OPERATION_ID, key.operationId)
            }
            try {
                startServiceCompat(applicationContext, intent)
            } catch (e: Exception) {
                // The registry keeps the exact process owner pending; a later
                // service/runtime reconciliation retries without false dispose.
                Log.w("ClawChat", "Unable to restart pending command cleanup", e)
            }
        }
    }


    private fun updateAgentSessionState(
        sessionId: String,
        sessionTitle: String,
        status: String,
        previewText: String,
        toolName: String?,
    ) {
        val state = upsertAgentSessionState(
            sessionId,
            sessionTitle,
            status,
            previewText,
            toolName
        )
        if (!isRunning || foregroundSessionId == null) {
            foregroundSessionId = state.sessionId
            startForeground(state.notificationId, buildNotification(state))
            isRunning = true
            acquireWakeLock()
            updateSummaryNotification()
        } else {
            scheduleNotificationUpdate(state.sessionId)
        }
    }

    private fun showToolApproval(
        sessionId: String,
        sessionTitle: String,
        approvalId: String,
        toolName: String,
        risk: String,
        detail: String? = null
    ) {
        val state = upsertAgentSessionState(
            sessionId,
            sessionTitle,
            "tooling",
            "",
            toolName
        )
        state.approval?.let { cancelApprovalPendingIntents(it) }
        state.approval = ToolApprovalNotificationState(
            sessionId = state.sessionId,
            approvalId = approvalId,
            toolName = toolName,
            risk = risk,
            detail = detail
        )
        if (!isRunning || foregroundSessionId == null) {
            foregroundSessionId = state.sessionId
            startForeground(state.notificationId, buildNotification(state))
            isRunning = true
            acquireWakeLock()
        } else {
            val manager = getSystemService(NotificationManager::class.java)
            manager.notify(state.notificationId, buildNotification(state))
        }
        updateSummaryNotification()
    }

    private fun clearToolApproval(sessionId: String, approvalId: String) {
        val state = activeSessions[sessionId] ?: return
        if (state.approval?.approvalId != approvalId) return
        state.approval?.let { cancelApprovalPendingIntents(it) }
        state.approval = null
        val manager = getSystemService(NotificationManager::class.java)
        manager.notify(state.notificationId, buildNotification(state))
    }

    private fun handleToolApprovalDecision(intent: Intent) {
        val sessionId = intent.getStringExtra(EXTRA_SESSION_ID) ?: return
        val approvalId = intent.getStringExtra(EXTRA_APPROVAL_ID) ?: return
        val approved = intent.getBooleanExtra(EXTRA_APPROVED, false)
        val state = activeSessions[sessionId] ?: return
        val approval = state.approval ?: return
        val owner = callbackOwnership.current ?: return
        if (!approval.beginDecision(sessionId, approvalId, owner.generation)) return
        getSystemService(NotificationManager::class.java)
            .notify(state.notificationId, buildNotification(state))
        val timeout = Runnable {
            if (approval.deliveryFailed(owner.generation)) {
                getSystemService(NotificationManager::class.java)
                    .notify(state.notificationId, buildNotification(state))
            }
        }
        mainHandler.postDelayed(timeout, APPROVAL_DELIVERY_TIMEOUT_MS)
        try {
            owner.value.invokeMethod(
                "onToolApprovalDecision",
                mapOf(
                    "sessionId" to sessionId,
                    "approvalId" to approvalId,
                    "approved" to approved
                ),
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        mainHandler.removeCallbacks(timeout)
                        val ownerStillCurrent =
                            callbackOwnership.current?.generation == owner.generation
                        val acknowledged = ownerStillCurrent &&
                            result == true &&
                            approval.acknowledge(owner.generation)
                        if (acknowledged && state.approval === approval) {
                            cancelApprovalPendingIntents(approval)
                            state.approval = null
                        } else {
                            approval.deliveryFailed(owner.generation)
                        }
                        getSystemService(NotificationManager::class.java)
                            .notify(state.notificationId, buildNotification(state))
                    }

                    override fun error(code: String, message: String?, details: Any?) {
                        failDelivery()
                    }

                    override fun notImplemented() {
                        failDelivery()
                    }

                    private fun failDelivery() {
                        mainHandler.removeCallbacks(timeout)
                        if (approval.deliveryFailed(owner.generation)) {
                            getSystemService(NotificationManager::class.java)
                                .notify(state.notificationId, buildNotification(state))
                        }
                    }
                }
            )
        } catch (_: Throwable) {
            mainHandler.removeCallbacks(timeout)
            if (approval.deliveryFailed(owner.generation)) {
                getSystemService(NotificationManager::class.java)
                    .notify(state.notificationId, buildNotification(state))
            }
        }
    }

    private fun invalidateCallbackOwner(generation: Long) {
        for (state in activeSessions.values) {
            val approval = state.approval ?: continue
            if (approval.deliveryFailed(generation)) {
                getSystemService(NotificationManager::class.java)
                    .notify(state.notificationId, buildNotification(state))
            }
        }
    }

    private fun approvalDecisionIntent(
        approval: ToolApprovalNotificationState,
        approved: Boolean
    ): Intent {
        val identity = ToolApprovalPendingIntentIdentity.create(
            ACTION_TOOL_APPROVAL_DECISION,
            approval.sessionId,
            approval.approvalId,
            approved
        )
        return Intent(this, AgentTaskService::class.java).apply {
            action = identity.action
            data = Uri.parse(identity.data)
            setPackage(packageName)
            putExtra(EXTRA_SESSION_ID, approval.sessionId)
            putExtra(EXTRA_APPROVAL_ID, approval.approvalId)
            putExtra(EXTRA_APPROVED, approved)
        }
    }

    private fun approvalPendingIntent(
        approval: ToolApprovalNotificationState,
        approved: Boolean
    ): PendingIntent = PendingIntent.getService(
        this,
        0,
        approvalDecisionIntent(approval, approved),
        PendingIntent.FLAG_CANCEL_CURRENT or PendingIntent.FLAG_IMMUTABLE
    )

    private fun cancelApprovalPendingIntents(
        approval: ToolApprovalNotificationState
    ) {
        for (approved in listOf(false, true)) {
            PendingIntent.getService(
                this,
                0,
                approvalDecisionIntent(approval, approved),
                PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE
            )?.cancel()
        }
    }

    private fun upsertAgentSessionState(
        sessionId: String,
        sessionTitle: String,
        status: String,
        previewText: String,
        toolName: String?
    ): AgentSessionNotification {
        val normalizedSessionId = sessionId.ifBlank { "default" }
        LiveUpdateNotifier.cancelPendingHold(normalizedSessionId)
        val state = activeSessions.getOrPut(normalizedSessionId) {
            AgentSessionNotification(
                sessionId = normalizedSessionId,
                sessionTitle = sessionTitle.ifBlank { "ClawChat" },
                status = status,
                preview = "",
                toolName = null,
                notificationId = notificationIdFor(normalizedSessionId)
            )
        }
        state.sessionTitle = sessionTitle.ifBlank { state.sessionTitle.ifBlank { "ClawChat" } }
        state.status = status
        state.preview = previewText.takeLast(220)
        state.toolName = toolName?.takeIf { it.isNotBlank() }
        return state
    }

    private fun scheduleNotificationUpdate(sessionId: String) {
        pendingNotificationSessionIds.add(sessionId)
        val now = System.currentTimeMillis()
        val elapsed = now - lastNotificationUpdateMs
        if (elapsed >= NOTIFICATION_THROTTLE_MS) {
            updateNotificationNow()
            return
        }
        if (notificationUpdateScheduled) return
        notificationUpdateScheduled = true
        mainHandler.postDelayed({
            notificationUpdateScheduled = false
            updateNotificationNow()
        }, NOTIFICATION_THROTTLE_MS - elapsed)
    }

    private fun updateNotificationNow() {
        lastNotificationUpdateMs = System.currentTimeMillis()
        val manager = getSystemService(NotificationManager::class.java)
        val sessionIds = pendingNotificationSessionIds.toList().ifEmpty {
            activeSessions.keys.toList()
        }
        pendingNotificationSessionIds.clear()
        for (sessionId in sessionIds) {
            val state = activeSessions[sessionId] ?: continue
            manager.notify(state.notificationId, buildNotification(state))
        }
        updateSummaryNotification()
    }

    private fun statusFromText(text: String): String {
        return when {
            text.contains("下载") -> "downloading"
            text.contains("思考") -> "thinking"
            text.contains("执行") -> "tooling"
            text.contains("生成") || text.contains("回复") -> "streaming"
            else -> DEFAULT_STATUS
        }
    }

    private fun statusTitle(state: AgentSessionNotification): String {
        val statusText = when (state.status) {
            "thinking" -> "机器正在思考..."
            "streaming" -> "机器正在回复..."
            "tooling" -> if (state.toolName.isNullOrBlank()) "机器正在执行工具..." else "机器正在执行工具: ${state.toolName}..."
            "downloading" -> "正在后台下载更新..."
            "complete" -> "机器任务完成"
            "error" -> "机器任务出错"
            else -> "机器正在执行任务..."
        }
        return "${state.sessionTitle} - $statusText"
    }

    private fun compactPreview(state: AgentSessionNotification, limit: Int = 100): String {
        return state.preview.replace(Regex("\\s+"), " ").trim().takeLast(limit)
            .ifBlank { statusTitle(state) }
    }

    @Suppress("DEPRECATION")
    private fun buildNotification(state: AgentSessionNotification): Notification {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
            putExtra("navigateToSession", state.sessionId)
        }
        val openPendingIntent = PendingIntent.getActivity(
            this,
            state.notificationId,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val stopIntent = Intent(this, AgentTaskService::class.java).apply {
            action = ACTION_STOP_AGENT
            putExtra(EXTRA_SESSION_ID, state.sessionId)
        }
        val stopPendingIntent = PendingIntent.getService(
            this,
            state.notificationId + 1,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val approval = state.approval
        val approvePendingIntent = approval?.let { approvalPendingIntent(it, true) }
        val denyPendingIntent = approval?.let { approvalPendingIntent(it, false) }

        val sessionChannel = NotificationChannelCatalog.forSession(approval != null).id
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, sessionChannel)
        } else {
            Notification.Builder(this)
        }

        val ongoing = state.status != "complete" && state.status != "error"
        val approvalDetail = approval?.detail?.takeIf { it.isNotBlank() }
        val preview = when {
            approval?.decisionInFlight == true -> "正在提交工具审批决定..."
            approval != null && approvalDetail != null ->
                "${approval.toolName} (${approval.risk}) 等待你的明确批准：$approvalDetail"
            approval != null -> "${approval.toolName} (${approval.risk}) 等待你的明确批准"
            else -> compactPreview(state)
        }
        builder
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(statusTitle(state))
            .setContentText(preview)
            .setStyle(
                Notification.BigTextStyle().bigText(
                    ApprovalNotificationText.bigText(
                        approvalDetail,
                        preview,
                        state.preview
                    )
                )
            )
            .setContentIntent(openPendingIntent)
            .setOngoing(ongoing)
            .setOnlyAlertOnce(true)
            .setCategory(Notification.CATEGORY_SERVICE)
            .setPriority(Notification.PRIORITY_LOW)
            .setGroup(AGENT_GROUP_KEY)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
        // The lock screen only ever sees a generic copy: a reply preview, a
        // session title, an approval detail, URL, or command stays behind the
        // unlock.
        val publicCopy = if (approval != null) {
            val approvalCopy = ApprovalNotificationText.publicCopy(approval)
            PublicNotificationCopy(approvalCopy.title, approvalCopy.text)
        } else {
            NotificationPrivacy.sessionStatus(state.status)
        }
        builder.setPublicVersion(
            buildPublicNotification(this, sessionChannel, publicCopy)
        )
        if (approval == null) {
            builder.addAction(R.mipmap.ic_launcher, "查看", openPendingIntent)
        }
        if (ongoing && approval == null) {
            builder
                .addAction(R.mipmap.ic_launcher, "停止", stopPendingIntent)
                .setProgress(0, 0, state.status == "thinking" || state.status == "downloading")
        }
        if (approval != null && !approval.decisionInFlight &&
            approvePendingIntent != null && denyPendingIntent != null) {
            builder
                .addAction(R.mipmap.ic_launcher, "拒绝", denyPendingIntent)
                .addAction(R.mipmap.ic_launcher, "允许一次", approvePendingIntent)
                .addAction(R.mipmap.ic_launcher, "停止", stopPendingIntent)
        }
        val payload = LiveUpdatePayload(
            state.sessionId, state.sessionTitle, state.status, preview, state.toolName, approval != null
        )
        LiveUpdateNotifier.decorateSessionBuilder(this, builder, payload)
        return builder.build()
    }

    @Suppress("DEPRECATION")
    private fun updateSummaryNotification() {
        val manager = getSystemService(NotificationManager::class.java)
        val activeCount = activeSessions.size
        if (activeCount <= 1) {
            manager.cancel(SUMMARY_NOTIFICATION_ID)
            return
        }
        val title = "${activeCount} 个机器任务运行中"
        val text = "${activeSessions.size} 个会话任务"
        val summaryChannel = NotificationChannelCatalog.status.id
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) Notification.Builder(this, summaryChannel) else Notification.Builder(this)
        val notification = builder.setSmallIcon(R.mipmap.ic_launcher).setContentTitle(title)
            .setContentText(text).setStyle(Notification.BigTextStyle().bigText(text))
            .setGroup(AGENT_GROUP_KEY).setGroupSummary(true).setOngoing(true).setOnlyAlertOnce(true)
            .setCategory(Notification.CATEGORY_SERVICE).setPriority(Notification.PRIORITY_LOW)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(buildPublicNotification(this, summaryChannel, NotificationPrivacy.summary(activeCount)))
            .build()
        manager.notify(SUMMARY_NOTIFICATION_ID, notification)
    }

    private fun hasActiveForegroundLeases(): Boolean =
        activeSessions.isNotEmpty()

    private fun promoteForegroundLease() {
        val nextAgent = activeSessions.values.firstOrNull()
        if (nextAgent != null) {
            foregroundSessionId = nextAgent.sessionId
            startForeground(nextAgent.notificationId, buildNotification(nextAgent))
            return
        }
        foregroundSessionId = null
    }

    private fun stopForegroundAndService() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        releaseWakeLock()
        stopSelfNormally()
    }

    private fun retireBaseSession(sessionId: String) {
        if (LiveUpdateNotifier.hasPendingHold(sessionId)) return
        if (commandContinuations.hasSession(CommandContinuationOwner.AGENT_BASH, sessionId)) {
            retiredBaseSessions.add(sessionId)
            activeSessions[sessionId]?.let { state ->
                state.status = "tooling"
                state.preview = "命令仍在运行..."
                state.toolName = "bash"
                val manager = getSystemService(NotificationManager::class.java)
                manager.notify(state.notificationId, buildNotification(state))
            }
            return
        }
        removeSessionNotification(sessionId)
    }

    private fun retireAllBaseSessions() {
        for (sessionId in activeSessions.keys.toList()) {
            retireBaseSession(sessionId)
        }
    }

    private fun onCommandKeyRetired(key: CommandOwnerKey) {
        if (key.owner != CommandContinuationOwner.AGENT_BASH) return
        cleanupCoordinator?.complete(key)
        if (Looper.myLooper() != Looper.getMainLooper()) { mainHandler.post { if (instance === this) applyCommandKeyRetired(key) }; return }
        applyCommandKeyRetired(key)
    }
    private fun applyCommandKeyRetired(key: CommandOwnerKey) {
        if ((retiredBaseSessions.contains(key.sessionId) || commandOnlySessions.contains(key.sessionId)) && !commandContinuations.hasSession(CommandContinuationOwner.AGENT_BASH, key.sessionId)) {
            retiredBaseSessions.remove(key.sessionId); commandOnlySessions.remove(key.sessionId); removeSessionNotification(key.sessionId)
        }
        if (commandContinuations.hasPendingRetirement(CommandContinuationOwner.AGENT_BASH)) scheduleCommandDisposalRetry()
        else { scheduleNextCommandTimeout(); if (hasActiveForegroundLeases()) acquireWakeLock() }
    }
    private fun scheduleNextCommandTimeout() {
        mainHandler.removeCallbacks(expireCommandContinuations)
        val deadline = commandContinuations.nextDeadlineEpochMs(CommandContinuationOwner.AGENT_BASH) ?: return
        mainHandler.postDelayed(expireCommandContinuations, if (deadline <= System.currentTimeMillis()) COMMAND_DISPOSAL_RETRY_MS else deadline - System.currentTimeMillis())
    }

    private fun scheduleCommandDisposalRetry() {
        if (Looper.myLooper() != Looper.getMainLooper()) { mainHandler.post { if (instance === this) scheduleCommandDisposalRetry() }; return }
        if (!commandContinuations.hasPendingRetirement(CommandContinuationOwner.AGENT_BASH)) return
        mainHandler.removeCallbacks(expireCommandContinuations)
        acquireWakeLock(COMMAND_CLEANUP_WAKE_LOCK_MS, scheduleRenewal = false)
        mainHandler.postDelayed(expireCommandContinuations, COMMAND_DISPOSAL_RETRY_MS)
    }

    private fun removeSessionNotification(sessionId: String) {
        if (commandContinuations.hasSession(CommandContinuationOwner.AGENT_BASH, sessionId)) {
            retiredBaseSessions.add(sessionId)
            return
        }
        LiveUpdateNotifier.cancelPendingHold(sessionId)
        val state = activeSessions.remove(sessionId) ?: return
        state.approval?.let { cancelApprovalPendingIntents(it) }
        pendingNotificationSessionIds.remove(sessionId)
        val manager = getSystemService(NotificationManager::class.java)
        val nextState = activeSessions.values.firstOrNull()
        if (foregroundSessionId == sessionId) {
            if (nextState != null) {
                foregroundSessionId = nextState.sessionId
                startForeground(nextState.notificationId, buildNotification(nextState))
            } else {
                foregroundSessionId = null
                promoteForegroundLease()
            }
        }
        manager.cancel(state.notificationId)
        updateSummaryNotification()
        isRunning = hasActiveForegroundLeases()
        if (!hasActiveForegroundLeases()) {
            stopForegroundAndService()
        }
    }

    private fun stopSelfNormally() {
        retiringNormally = true
        stopSelf()
    }

    private fun clearAllSessionNotifications() {
        val manager = getSystemService(NotificationManager::class.java)
        for (state in activeSessions.values) {
            state.approval?.let { cancelApprovalPendingIntents(it) }
            manager.cancel(state.notificationId)
        }
        manager.cancel(SUMMARY_NOTIFICATION_ID)
        activeSessions.clear()
        retiredBaseSessions.clear()
        commandOnlySessions.clear()
        pendingNotificationSessionIds.clear()
        foregroundSessionId = null
        isRunning = false
    }

    private fun holdTerminalLiveUpdate(sessionId: String, isError: Boolean) {
        val state = activeSessions[sessionId] ?: return
        state.status = if (isError) "error" else "complete"
        val manager = getSystemService(NotificationManager::class.java)
        manager.notify(state.notificationId, buildNotification(state))
        LiveUpdateNotifier.transitionToTerminalWithHold(sessionId, isError) {
            if (activeSessions[sessionId]?.status == state.status) {
                removeSessionNotification(sessionId)
            }
        }
    }

    private fun hasWakeLockJustification(): Boolean =
        hasActiveForegroundLeases() ||
            commandContinuations.hasPendingRetirement(CommandContinuationOwner.AGENT_BASH)

    private fun acquireWakeLock(
        timeoutMs: Long = WAKE_LOCK_TIMEOUT_MS,
        scheduleRenewal: Boolean = true,
    ) {
        if (!hasWakeLockJustification()) {
            releaseWakeLock()
            return
        }
        releaseWakeLock()
        val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
        wakeLock = powerManager.newWakeLock(
            PowerManager.PARTIAL_WAKE_LOCK,
            "ClawChat::AgentTaskWakeLock"
        ).apply {
            setReferenceCounted(false)
            acquire(timeoutMs)
        }
        wakeLockHandler.removeCallbacks(renewWakeLock)
        if (isRunning && scheduleRenewal) {
            wakeLockHandler.postDelayed(renewWakeLock, WAKE_LOCK_RENEWAL_MS)
        }
    }

    private fun releaseWakeLock() {
        wakeLockHandler.removeCallbacks(renewWakeLock)
        wakeLock?.let {
            if (it.isHeld) {
                runCatching { it.release() }.onFailure { e -> Log.w("ClawChat", "AgentTask wake lock release failed", e) }
            }
        }
        wakeLock = null
    }

}
