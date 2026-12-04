package com.anka.clawbot

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaRecorder
import android.os.Build
import android.os.Bundle
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.speech.tts.TextToSpeech
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.Locale
import java.util.UUID

internal fun MainActivity.handleAudioSpeechMethod(
    call: MethodCall,
    result: MethodChannel.Result,
): Boolean {
    when (call.method) {
        "hasAudioPermission" -> {
            result.success(
                ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
            )
        }
        "requestAudioPermission" -> {
            try {
                if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO)
                    != PackageManager.PERMISSION_GRANTED
                ) {
                    ActivityCompat.requestPermissions(
                        this,
                        arrayOf(Manifest.permission.RECORD_AUDIO),
                        MainActivity.AUDIO_PERMISSION_REQUEST
                    )
                }
                result.success(true)
            } catch (e: Exception) {
                result.error("AUDIO_ERROR", e.message, null)
            }
        }
        "startRecording" -> {
            val operationId = call.argument<String>("operationId")
            if (operationId.isNullOrBlank()) {
                result.error("INVALID_ARGS", "operationId required", null)
                return true
            }
            var recorder: MediaRecorder? = null
            var path: String? = null
            try {
                if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO)
                    != PackageManager.PERMISSION_GRANTED
                ) {
                    ActivityCompat.requestPermissions(this, arrayOf(Manifest.permission.RECORD_AUDIO), MainActivity.AUDIO_PERMISSION_REQUEST)
                    result.error("PERMISSION_DENIED", "Audio permission not granted", null)
                    return true
                }
                if (mediaRecorder != null || recordingOperationId != null) {
                    result.error("RECORD_BUSY", "A recording is already active", null)
                    return true
                }
                cleanupOldWhisperRecordingCache()
                val uniquePath = File(
                    applicationContext.cacheDir,
                    "whisper_${UUID.randomUUID()}.m4a"
                ).canonicalPath
                path = uniquePath
                @Suppress("DEPRECATION")
                val createdRecorder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    MediaRecorder(this)
                } else {
                    MediaRecorder()
                }
                recorder = createdRecorder
                createdRecorder.setAudioSource(MediaRecorder.AudioSource.MIC)
                createdRecorder.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
                createdRecorder.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
                createdRecorder.setAudioSamplingRate(16000)
                createdRecorder.setAudioEncodingBitRate(64000)
                createdRecorder.setAudioChannels(1)
                createdRecorder.setOutputFile(uniquePath)
                createdRecorder.prepare()
                createdRecorder.start()
                mediaRecorder = createdRecorder
                recordingPath = uniquePath
                recordingOperationId = operationId
                result.success(mapOf("operationId" to operationId, "path" to uniquePath))
            } catch (e: Exception) {
                try { recorder?.release() } catch (_: Exception) {}
                if (mediaRecorder === recorder) mediaRecorder = null
                if (recordingOperationId == operationId) recordingOperationId = null
                if (recordingPath == path) recordingPath = null
                deleteWhisperRecordingCache(path)
                result.error("RECORD_ERROR", "Recording failed", null)
            }
        }
        "stopRecording" -> {
            val operationId = call.argument<String>("operationId")
            if (operationId.isNullOrBlank()) {
                result.error("INVALID_ARGS", "operationId required", null)
                return true
            }
            if (operationId != recordingOperationId) {
                result.success(mapOf("operationId" to operationId, "path" to null, "stopped" to false))
                return true
            }
            val recorder = mediaRecorder
            val path = recordingPath
            mediaRecorder = null
            recordingPath = null
            recordingOperationId = null
            try {
                recorder?.stop()
                recorder?.release()
                result.success(mapOf("operationId" to operationId, "path" to path, "stopped" to true))
            } catch (e: Exception) {
                try { recorder?.release() } catch (_: Exception) {}
                deleteWhisperRecordingCache(path)
                result.error("RECORD_ERROR", "Recording stop failed", null)
            }
        }
        "startSpeechRecognition" -> {
            try {
                if (pendingSpeechResult != null) {
                    result.error("SPEECH_BUSY", "Speech recognition already in progress", null)
                    return true
                }
                val language = call.argument<String>("language") ?: "zh-CN"
                val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                    putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                    putExtra(RecognizerIntent.EXTRA_LANGUAGE, language)
                    putExtra(RecognizerIntent.EXTRA_PROMPT, "请说话...")
                    putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
                }
                if (intent.resolveActivity(packageManager) != null) {
                    pendingSpeechResult = result
                    try {
                        startActivityForResult(intent, MainActivity.SPEECH_REQUEST)
                    } catch (e: Exception) {
                        pendingSpeechResult = null
                        result.error("SPEECH_ERROR", e.message, null)
                    }
                } else if (SpeechRecognizer.isRecognitionAvailable(this)) {
                    if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO)
                        != PackageManager.PERMISSION_GRANTED
                    ) {
                        result.error("AUDIO_PERMISSION_REQUIRED", "Microphone permission required", null)
                        return true
                    }
                    destroySpeechRecognizer()
                    val recognizer = SpeechRecognizer.createSpeechRecognizer(this)
                    speechRecognizer = recognizer
                    pendingSpeechResult = result
                    recognizer.setRecognitionListener(object : RecognitionListener {
                        override fun onReadyForSpeech(params: Bundle?) {}
                        override fun onBeginningOfSpeech() {}
                        override fun onRmsChanged(rmsdB: Float) {}
                        override fun onBufferReceived(buffer: ByteArray?) {}
                        override fun onEndOfSpeech() {}
                        override fun onPartialResults(partialResults: Bundle?) {}
                        override fun onEvent(eventType: Int, params: Bundle?) {}

                        override fun onResults(results: Bundle?) {
                            val pending = pendingSpeechResult
                            pendingSpeechResult = null
                            destroySpeechRecognizer()
                            val text = results
                                ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                                ?.firstOrNull()
                                .orEmpty()
                            pending?.success(text)
                        }

                        override fun onError(error: Int) {
                            val pending = pendingSpeechResult
                            pendingSpeechResult = null
                            destroySpeechRecognizer()
                            when (error) {
                                SpeechRecognizer.ERROR_NO_MATCH,
                                SpeechRecognizer.ERROR_SPEECH_TIMEOUT,
                                SpeechRecognizer.ERROR_CLIENT -> pending?.success("")
                                SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS ->
                                    pending?.error("AUDIO_PERMISSION_REQUIRED", "Microphone permission required", null)
                                else ->
                                    pending?.error("SPEECH_ERROR", "Speech recognizer error ($error)", null)
                            }
                        }
                    })
                    try {
                        recognizer.startListening(intent)
                    } catch (e: Exception) {
                        pendingSpeechResult = null
                        destroySpeechRecognizer()
                        result.error("SPEECH_ERROR", e.message, null)
                    }
                } else {
                    result.error("SPEECH_UNAVAILABLE", "No speech recognition available", null)
                }
            } catch (e: Exception) {
                pendingSpeechResult = null
                destroySpeechRecognizer()
                result.error("SPEECH_ERROR", e.message, null)
            }
        }
        "stopSpeechRecognition" -> {
            try {
                speechRecognizer?.stopListening()
                result.success(true)
            } catch (e: Exception) {
                result.error("SPEECH_STOP_ERROR", e.message, null)
            }
        }
        "cancelSpeechRecognition" -> {
            try {
                destroySpeechRecognizer()
                pendingSpeechResult?.success("")
                pendingSpeechResult = null
                result.success(true)
            } catch (e: Exception) {
                pendingSpeechResult = null
                result.error("SPEECH_CANCEL_ERROR", e.message, null)
            }
        }
        "speakText" -> {
            val rawText = call.argument<String>("text")?.trim().orEmpty()
            val language = call.argument<String>("language") ?: "zh-CN"
            if (rawText.isEmpty()) {
                result.success(false)
            } else {
                val bounded = rawText.take(2000)
                try {
                    speakWithNativeTts(bounded, language)
                    result.success(true)
                } catch (e: Exception) {
                    result.success(false)
                }
            }
        }
        "stopSpeaking" -> {
            try {
                pendingTtsUtterance = null
                textToSpeech?.stop()
                result.success(true)
            } catch (_: Exception) {
                result.success(false)
            }
        }
        else -> return false
    }
    return true
}

internal fun MainActivity.deleteWhisperRecordingCache(path: String?) {
    if (path == null) return
    try {
        val cacheRoot = applicationContext.cacheDir.canonicalFile
        val candidate = File(path).canonicalFile
        val insideCache = candidate.path.startsWith(cacheRoot.path + File.separator)
        if (insideCache && candidate.name.startsWith("whisper_") && candidate.name.endsWith(".m4a")) {
            candidate.delete()
        }
    } catch (_: Exception) {
        // Recording cleanup is best effort and restricted to app-owned files.
    }
}

internal fun MainActivity.cleanupOldWhisperRecordingCache() {
    val activePath = try { recordingPath?.let { File(it).canonicalPath } } catch (_: Exception) { null }
    val cutoff = System.currentTimeMillis() - MainActivity.WHISPER_ORPHAN_MAX_AGE_MS
    try {
        applicationContext.cacheDir.listFiles()?.forEach { candidate ->
            if (!candidate.name.startsWith("whisper_") || !candidate.name.endsWith(".m4a")) return@forEach
            val canonical = try { candidate.canonicalPath } catch (_: Exception) { return@forEach }
            if (canonical == activePath || candidate.lastModified() <= 0L || candidate.lastModified() > cutoff) {
                return@forEach
            }
            deleteWhisperRecordingCache(canonical)
        }
    } catch (_: Exception) {
        // Orphan cleanup must not interfere with recording startup.
    }
}


internal fun MainActivity.speakWithNativeTts(text: String, language: String) {
    val locale = Locale.forLanguageTag(language.replace('_', '-'))
    val existing = textToSpeech
    if (existing != null && ttsReady) {
        try { existing.language = locale } catch (_: Exception) {}
        existing.speak(text, TextToSpeech.QUEUE_FLUSH, null, "clawchat-${System.currentTimeMillis()}")
        return
    }
    pendingTtsUtterance = text to language
    if (existing != null) return
    textToSpeech = TextToSpeech(applicationContext) { status ->
        if (status == TextToSpeech.SUCCESS) {
            ttsReady = true
            val pending = pendingTtsUtterance
            pendingTtsUtterance = null
            if (pending != null) {
                val tts = textToSpeech ?: return@TextToSpeech
                val pendingLocale = Locale.forLanguageTag(pending.second.replace('_', '-'))
                try { tts.language = pendingLocale } catch (_: Exception) {}
                tts.speak(
                    pending.first,
                    TextToSpeech.QUEUE_FLUSH,
                    null,
                    "clawchat-${System.currentTimeMillis()}",
                )
            }
        } else {
            ttsReady = false
            pendingTtsUtterance = null
        }
    }
}

internal fun MainActivity.destroyTextToSpeech() {
    pendingTtsUtterance = null
    ttsReady = false
    val tts = textToSpeech
    textToSpeech = null
    if (tts != null) {
        try { tts.stop() } catch (_: Exception) {}
        try { tts.shutdown() } catch (_: Exception) {}
    }
}

internal fun MainActivity.destroySpeechRecognizer() {
    val sr = speechRecognizer
    speechRecognizer = null
    if (sr != null) {
        try { sr.cancel() } catch (_: Exception) {}
        try { sr.destroy() } catch (_: Exception) {}
    }
}

