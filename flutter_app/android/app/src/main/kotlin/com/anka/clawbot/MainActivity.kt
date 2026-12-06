package com.anka.clawbot

import android.app.Activity
import android.content.Intent
import android.media.MediaRecorder
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.speech.tts.TextToSpeech
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.IdentityHashMap
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val CHANNEL = "com.anka.clawbot/native"

    internal lateinit var bootstrapManager: BootstrapManager
    internal lateinit var processManager: ProcessManager
    internal lateinit var phoneIntentManager: PhoneIntentManager
    private val setupDone = java.util.concurrent.atomic.AtomicBoolean(false)
    internal val secureImportExecutor = Executors.newFixedThreadPool(2) { task ->
        Thread(task, "clawchat-secure-import").apply { isDaemon = true }
    }
    internal var pendingSpeechResult: MethodChannel.Result? = null
    internal var speechRecognizer: SpeechRecognizer? = null
    internal var textToSpeech: TextToSpeech? = null
    internal var ttsReady = false
    internal var pendingTtsUtterance: Pair<String, String>? = null
    internal var mediaRecorder: MediaRecorder? = null
    internal var recordingPath: String? = null
    internal var recordingOperationId: String? = null
    internal var pendingNavigateToSessionId: String? = null
    internal var pendingDueScheduleTrigger: Boolean = false
    internal var pendingShareIntent: Map<String, Any?>? = null
    internal var pendingFloatingPayload: Map<String, Any?>? = null
    internal var shareCallbackChannel: MethodChannel? = null
    private val agentCallbackOwners =
        IdentityHashMap<FlutterEngine, Pair<MethodChannel, Long>>()
    private val floatingCallbackOwners =
        IdentityHashMap<FlutterEngine, Pair<MethodChannel, Long>>()
    internal var activityResumed = false
    private val pendingPlatformCalls = PendingPlatformCallRegistry()
    internal val sharedIntentCacheLock = Any()
    internal val pickedContentCacheDirName = "clawchat_picked_content"
    internal val pickedContentMaxAgeMs = 24L * 60L * 60L * 1000L

    internal fun safeRunOnUiThread(action: () -> Unit) {
        if (isDestroyed || isFinishing) return
        runOnUiThread {
            if (!isDestroyed && !isFinishing) action()
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val filesDir = applicationContext.filesDir.absolutePath
        val nativeLibDir = applicationContext.applicationInfo.nativeLibraryDir
        val cleanupCoordinator = try {
            CommandCleanupCoordinatorProvider.get(applicationContext)
        } catch (error: Exception) {
            // Legacy cleanup is best effort for direct commands. Explicit
            // continuation still fails closed through its typed unavailable path.
            Log.w("ClawChat", "Legacy command cleanup coordinator unavailable", error)
            null
        }
        TerminalSessionService.initializeCleanupCoordinator(cleanupCoordinator)
        AgentTaskService.initializeCleanupCoordinator(cleanupCoordinator)

        bootstrapManager = BootstrapManager(applicationContext, filesDir, nativeLibDir)
        processManager = ProcessManager(filesDir, nativeLibDir, cleanupCoordinator)
        phoneIntentManager = PhoneIntentManager(this) { activityResumed }
        cleanupPickedContentCache()

        if (setupDone.compareAndSet(false, true)) {
            // Reconcile a few bounded journal batches off the UI thread. Each
            // native call advances its process-local cursor and caps work.
            secureImportExecutor.execute {
                try { bootstrapManager.setupDirectories() } catch (e: Exception) { Log.e("ClawChat", "setupDirectories failed", e) }
                try { bootstrapManager.writeResolvConf() } catch (e: Exception) { Log.e("ClawChat", "writeResolvConf failed", e) }
                try {
                    val uploadsPath = bootstrapManager.prepareWorkspaceUploadsDirectory()
                    repeat(4) { SecureImportNative.reconcileImports(uploadsPath) }
                } catch (_: Throwable) {
                    Log.w("ClawChat", "secure import reconciliation unavailable")
                }
            }
        }

        val mainChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        shareCallbackChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            SHARE_CALLBACK_CHANNEL
        )

        mainChannel.setMethodCallHandler { call, rawResult ->
            // Every result is tracked so a torn-down activity/engine can fail
            // it instead of leaving the Dart future pending forever.
            val result = pendingPlatformCalls.track(rawResult)
            val handled = when (call.method) {
                "consumePendingNavigateToSession" -> {
                    result.success(pendingNavigateToSessionId)
                    pendingNavigateToSessionId = null
                    true
                }
                "consumePendingDueScheduleTrigger" -> {
                    result.success(pendingDueScheduleTrigger)
                    pendingDueScheduleTrigger = false
                    true
                }
                "consumePendingShareIntent" -> {
                    result.success(pendingShareIntent)
                    pendingShareIntent = null
                    true
                }
                else -> false
            }
            if (!handled) {
                val delegated = handleProotMethod(call, result, nativeLibDir) ||
                    handleRootfsImportMethod(call, result, filesDir) ||
                    handleAudioSpeechMethod(call, result) ||
                    handleNotificationScheduleMethod(call, result) ||
                    handleUpdateMethod(call, result) ||
                    handleFloatingAndPhoneMethod(call, result)
                if (!delegated) {
                    result.notImplemented()
                }
            }
        }

        val callbackChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            AGENT_CALLBACK_CHANNEL
        )
        detachAgentCallbackChannel(flutterEngine)
        val callbackGeneration = AgentTaskService.attachCallbackChannel(callbackChannel)
        agentCallbackOwners[flutterEngine] = callbackChannel to callbackGeneration

        val floatingChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            FLOATING_CALLBACK_CHANNEL
        )
        detachFloatingCallbackChannel(flutterEngine)
        val floatingGeneration = FloatingAssistService.attachCallbackChannel(floatingChannel)
        floatingCallbackOwners[flutterEngine] = floatingChannel to floatingGeneration

        createNotificationChannel()
        createAgentCompleteNotificationChannel()
        requestNotificationPermission()
        handleNavigateToSession(intent)
        handleDueScheduleIntent(intent)
        handleShareIntent(intent)
        handleFloatingPendingIntent(intent)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        // A result that can no longer reach Dart must be failed, not dropped,
        // and no later call may wait on an engine that is already gone.
        pendingPlatformCalls.close(
            "PLATFORM_CALL_CANCELLED",
            "Flutter engine was detached before the platform call completed",
        )
        detachAgentCallbackChannel(flutterEngine)
        detachFloatingCallbackChannel(flutterEngine)
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private fun detachAgentCallbackChannel(flutterEngine: FlutterEngine) {
        val owner = agentCallbackOwners.remove(flutterEngine) ?: return
        AgentTaskService.detachCallbackChannel(owner.first, owner.second)
    }

    private fun detachFloatingCallbackChannel(flutterEngine: FlutterEngine) {
        val owner = floatingCallbackOwners.remove(flutterEngine) ?: return
        FloatingAssistService.detachCallbackChannel(owner.first, owner.second)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleNavigateToSession(intent)
        handleDueScheduleIntent(intent)
        handleShareIntent(intent)
        handleFloatingPendingIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        activityResumed = true
        FloatingAssistService.setHostAppForeground(true)
    }

    override fun onPause() {
        activityResumed = false
        FloatingAssistService.setHostAppForeground(false)
        super.onPause()
    }

    @Suppress("DEPRECATION", "UNCHECKED_CAST")
    private fun handleFloatingPendingIntent(intent: Intent?) {
        if (intent == null || intent.getBooleanExtra(FLOATING_CONSUMED_EXTRA, false)) return
        val raw = intent.getSerializableExtra(
            FloatingAssistService.EXTRA_FLOATING_PENDING_PAYLOAD
        ) as? Map<*, *> ?: return
        intent.putExtra(FLOATING_CONSUMED_EXTRA, true)
        val payload = HashMap<String, Any?>()
        for ((k, v) in raw) {
            if (k is String) payload[k] = v
        }
        val imagePathsRaw = payload.remove("screenImagePaths") as? List<*>
        val imagePath = payload.remove("screenImagePath")?.toString()?.trim().orEmpty()
        val pathsToRead = buildList {
            if (!imagePathsRaw.isNullOrEmpty()) {
                for (item in imagePathsRaw.take(FloatingLongCaptureLogic.MAX_LONG_VISION_PAGES)) {
                    val p = item?.toString()?.trim().orEmpty()
                    if (p.isNotEmpty()) add(p)
                }
            } else if (imagePath.isNotEmpty()) {
                add(imagePath)
            }
        }
        if (pathsToRead.isNotEmpty()) {
            val loadedImages = ArrayList<String>(pathsToRead.size)
            val cacheRoot = try { cacheDir.canonicalFile } catch (_: Exception) { null }
            for (path in pathsToRead) {
                try {
                    val file = java.io.File(path).canonicalFile
                    if (cacheRoot != null &&
                        file.path.startsWith(cacheRoot.path + java.io.File.separator) &&
                        file.isFile
                    ) {
                        val bytes = file.readBytes()
                        file.delete()
                        if (bytes.isNotEmpty() && bytes.size <= 1024 * 1024) {
                            loadedImages.add(
                                android.util.Base64.encodeToString(bytes, android.util.Base64.NO_WRAP),
                            )
                        }
                    }
                } catch (_: Exception) {
                }
            }
            if (loadedImages.isNotEmpty()) {
                payload["screenImages"] = loadedImages
                if ((payload["screenImageBase64"] as? String).isNullOrBlank()) {
                    payload["screenImageBase64"] = loadedImages.first()
                }
            }
        }
        pendingFloatingPayload = payload
        val channel = floatingCallbackOwners.values.firstOrNull()?.first ?: return
        safeRunOnUiThread {
            try {
                channel.invokeMethod(
                    "onFloatingPendingPayload",
                    payload,
                    object : MethodChannel.Result {
                        override fun success(result: Any?) {
                            if (result == true && pendingFloatingPayload === payload) {
                                pendingFloatingPayload = null
                            }
                        }

                        override fun error(
                            errorCode: String,
                            errorMessage: String?,
                            errorDetails: Any?,
                        ) {
                        }

                        override fun notImplemented() {
                        }
                    },
                )
            } catch (_: Exception) {
            }
        }
    }

    private fun handleNavigateToSession(intent: Intent?) {
        val sessionId = intent?.getStringExtra("navigateToSession") ?: return
        pendingNavigateToSessionId = sessionId
        val messenger = flutterEngine?.dartExecutor?.binaryMessenger ?: return
        MethodChannel(messenger, AGENT_CALLBACK_CHANNEL).invokeMethod(
            "navigateToSession",
            mapOf("sessionId" to sessionId),
            object : MethodChannel.Result {
                override fun success(result: Any?) {
                    if (pendingNavigateToSessionId == sessionId) {
                        pendingNavigateToSessionId = null
                    }
                }

                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                }

                override fun notImplemented() {
                }
            }
        )
    }

    private fun handleDueScheduleIntent(intent: Intent?) {
        if (intent?.getBooleanExtra(ScheduleWakeupScheduler.EXTRA_TRIGGER_DUE_SCHEDULES, false) != true) {
            return
        }
        intent.removeExtra(ScheduleWakeupScheduler.EXTRA_TRIGGER_DUE_SCHEDULES)
        pendingDueScheduleTrigger = true
        val messenger = flutterEngine?.dartExecutor?.binaryMessenger ?: return
        MethodChannel(messenger, AGENT_CALLBACK_CHANNEL).invokeMethod(
            "scheduledTasksDue",
            null,
            object : MethodChannel.Result {
                override fun success(result: Any?) {
                    pendingDueScheduleTrigger = false
                }

                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                }

                override fun notImplemented() {
                }
            }
        )
    }

    override fun onDestroy() {
        // No Dart caller is left waiting: every in-flight platform call fails
        // with a definite cancellation error, and the registry latches so a
        // straggler handler cannot start a new wait on a dead activity.
        pendingPlatformCalls.close(
            "ACTIVITY_DESTROYED",
            "Activity was destroyed before the platform call completed",
        )
        for (engine in agentCallbackOwners.keys.toList()) {
            detachAgentCallbackChannel(engine)
        }
        for (engine in floatingCallbackOwners.keys.toList()) {
            detachFloatingCallbackChannel(engine)
        }
        destroySpeechRecognizer()
        destroyTextToSpeech()
        try { pendingSpeechResult?.success("") } catch (_: Exception) {}
        pendingSpeechResult = null
        val abandonedRecordingPath = recordingPath
        try { mediaRecorder?.stop() } catch (_: Exception) {}
        try { mediaRecorder?.release() } catch (_: Exception) {}
        mediaRecorder = null
        recordingPath = null
        recordingOperationId = null
        deleteWhisperRecordingCache(abandonedRecordingPath)
        cleanupOldWhisperRecordingCache()
        secureImportExecutor.shutdownNow()
        super.onDestroy()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == SPEECH_REQUEST) {
            val pending = pendingSpeechResult
            pendingSpeechResult = null
            if (resultCode == Activity.RESULT_OK && data != null) {
                val results = data.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)
                pending?.success(results?.firstOrNull() ?: "")
            } else {
                pending?.success("")
            }
        }
    }

    companion object {
        const val CHANNEL_ID = NotificationChannelSpec.LEGACY_MAIN_ID

        /** Tool-result images above this size stay text. */
        const val MAX_TOOL_RESULT_IMAGE_BYTES = 2L * 1024L * 1024L
        const val AGENT_CALLBACK_CHANNEL = "com.anka.clawbot/native/agent_callbacks"
        const val SHARE_CALLBACK_CHANNEL = "com.anka.clawbot/native/share_callbacks"
        const val FLOATING_CALLBACK_CHANNEL = "com.anka.clawbot/native/floating_callbacks"
        const val FLOATING_CONSUMED_EXTRA = "com.anka.clawbot.FLOATING_CONSUMED"
        const val AGENT_COMPLETE_CHANNEL_ID = NotificationChannelSpec.COMPLETION_ID
        const val NOTIFICATION_PERMISSION_REQUEST = 1001
        const val STORAGE_PERMISSION_REQUEST = 1003
        const val AUDIO_PERMISSION_REQUEST = 1004
        const val SPEECH_REQUEST = 1005
        const val AGENT_COMPLETE_NOTIFICATION_ID = 2002
        const val WHISPER_ORPHAN_MAX_AGE_MS = 24L * 60L * 60L * 1000L
        const val SHARE_CONSUMED_EXTRA = "com.anka.clawbot.SHARE_CONSUMED"
        const val MAX_SHARED_IMAGE_BYTES = 3L * 1024L * 1024L
        const val MAX_SHARED_IMAGES = 9
        const val SHARED_INTENT_CACHE_DIR = "shared_intents"
        const val SHARED_INTENT_CACHE_TTL_MS = 7L * 24L * 60L * 60L * 1000L
    }
}
