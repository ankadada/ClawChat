package com.anka.clawbot

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import android.util.Log
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID

internal fun MainActivity.handleShareIntent(intent: Intent?) {
    if (intent == null || intent.getBooleanExtra(MainActivity.SHARE_CONSUMED_EXTRA, false)) return
    val action = intent.action ?: return
    if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return

    val shareIntent = Intent(intent)
    intent.putExtra(MainActivity.SHARE_CONSUMED_EXTRA, true)
    Thread {
        cleanupOldSharedIntentCache()
        val payload = try {
            parseShareIntent(shareIntent)
        } catch (_: Exception) {
            mapOf(
                "text" to "",
                "subject" to null,
                "images" to emptyList<Map<String, Any?>>(),
                "errors" to listOf("Unable to import shared content")
            )
        }
        safeRunOnUiThread {
            deliverSharePayload(payload)
        }
    }.start()
}

internal fun MainActivity.deliverSharePayload(payload: Map<String, Any?>) {
    val hasText = (payload["text"] as? String)?.isNotBlank() == true
    val hasImages = (payload["images"] as? List<*>)?.isNotEmpty() == true
    val hasErrors = (payload["errors"] as? List<*>)?.isNotEmpty() == true
    if (!hasText && !hasImages && !hasErrors) return

    pendingShareIntent = payload
    shareCallbackChannel?.invokeMethod(
        "onShareIntent",
        payload,
        object : MethodChannel.Result {
            override fun success(result: Any?) {
                if (result == true) pendingShareIntent = null
            }

            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
            }

            override fun notImplemented() {
            }
        }
    )
}

internal fun MainActivity.parseShareIntent(intent: Intent): Map<String, Any?> {
    val rawText =
        intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()?.trim().orEmpty()
    val rawSubject =
        intent.getCharSequenceExtra(Intent.EXTRA_SUBJECT)?.toString()?.trim()
    val textTruncation =
        SharedIntentLimits.truncateUtf8(rawText, SharedIntentLimits.MAX_TEXT_BYTES)
    val subjectTruncation = rawSubject?.let {
        SharedIntentLimits.truncateUtf8(it, SharedIntentLimits.MAX_SUBJECT_BYTES)
    }
    val text = textTruncation.text
    val subject = subjectTruncation?.text
    val images = mutableListOf<Map<String, Any?>>()
    val errors = mutableListOf<String>()
    if (textTruncation.droppedBytes > 0) {
        errors.add(
            "Shared text was truncated to ${SharedIntentLimits.MAX_TEXT_BYTES} bytes"
        )
    }
    if (subjectTruncation != null && subjectTruncation.droppedBytes > 0) {
        errors.add(
            "Shared subject was truncated to ${SharedIntentLimits.MAX_SUBJECT_BYTES} bytes"
        )
    }
    var imageCandidates = 0
    var skippedImageCount = 0

    val streamUris = sharedStreamUris(intent)
    if (streamUris.droppedCount > 0) {
        errors.add(
            "Shared link limit is ${SharedIntentLimits.MAX_STREAM_URIS}; " +
                "skipped ${streamUris.droppedCount} extra item(s)"
        )
    }

    for (uri in streamUris.items) {
        val mimeType = sharedStreamMimeType(uri, intent.type.orEmpty())
        if (!mimeType.startsWith("image/")) {
            errors.add("Unsupported shared file type: ${mimeType.ifBlank { "unknown" }}")
            continue
        }
        if (imageCandidates >= MainActivity.MAX_SHARED_IMAGES) {
            skippedImageCount += 1
            continue
        }
        val imageIndex = imageCandidates
        imageCandidates += 1
        try {
            images.add(copySharedImageToCache(uri, imageIndex, mimeType))
        } catch (e: Exception) {
            // Fail closed with an actionable reason: a file:// share has
            // no read grant, and this app never reads an arbitrary path.
            errors.add(
                SharedIntentLimits.unreadableSharedStreamMessage(
                    fileScheme = uri.scheme == "file"
                )
            )
        }
    }
    if (skippedImageCount > 0) {
        errors.add(
            "Shared image limit is $MainActivity.MAX_SHARED_IMAGES; skipped $skippedImageCount extra image(s)"
        )
    }

    return mapOf(
        "text" to text,
        "subject" to subject,
        "images" to images,
        "errors" to errors
    )
}

/**
 * MIME type for one shared stream: the provider's answer first, then the
 * type the sending app declared. A file:// URI has no ContentResolver type
 * at all, so when the sender also omits Intent.type the file name is
 * consulted; a name that is not a known image keeps the previous
 * fail-closed unsupported-type behaviour.
 */
internal fun MainActivity.sharedStreamMimeType(uri: Uri, declaredType: String): String {
    val providerType = contentResolver.getType(uri)
    if (!providerType.isNullOrBlank()) return providerType
    if (declaredType.isNotBlank()) return declaredType
    if (uri.scheme == "file") {
        SharedIntentLimits.imageMimeTypeForName(uri.lastPathSegment.orEmpty())
            ?.let { return it }
    }
    return ""
}

@Suppress("DEPRECATION")
internal fun MainActivity.sharedStreamUris(intent: Intent): SharedIntentLimits.BoundedItems<Uri> {
    val single = intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
    val multiple = intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
    val clipData = intent.clipData
    val candidates = sequence {
        yield(single)
        if (multiple != null) yieldAll(multiple)
        if (clipData != null) {
            for (i in 0 until clipData.itemCount) {
                yield(clipData.getItemAt(i).uri)
            }
        }
    }
    // Deduplicate before the cap: a sender that repeats one URI cannot
    // exhaust the budget and starve a genuinely new attachment.
    return SharedIntentLimits.collectDistinct(
        limit = SharedIntentLimits.MAX_STREAM_URIS,
        keyOf = { it.toString() },
        values = candidates
    )
}

internal fun MainActivity.copySharedImageToCache(
    uri: Uri,
    index: Int,
    mimeType: String
): Map<String, Any?> {
    val declaredSize = queryOpenableLong(uri, OpenableColumns.SIZE)
    if (declaredSize != null && declaredSize > MainActivity.MAX_SHARED_IMAGE_BYTES) {
        throw IllegalArgumentException(
            "Shared image is too large (${declaredSize} bytes)"
        )
    }

    val displayName = queryOpenableString(uri, OpenableColumns.DISPLAY_NAME)
        ?: "shared-image-$index${extensionForMime(mimeType)}"
    val safeName = sanitizeSharedFileName(displayName)
    val dir = File(cacheDir, MainActivity.SHARED_INTENT_CACHE_DIR).apply { mkdirs() }
    val finalName = "${System.currentTimeMillis()}-$index-" +
        "${UUID.randomUUID().toString().take(8)}-$safeName"

    // Copy, quota check, eviction, and publish share one lock: two Intents
    // arriving back to back must not both pass the budget check and write.
    // The writer copies into a random temp file first, so a failed or
    // interrupted provider read leaves neither a partial entry nor an
    // already-evicted victim behind.
    val published = synchronized(sharedIntentCacheLock) {
        SharedIntentCacheWriter.store(
            directory = dir,
            finalName = finalName,
            maxSingleFileBytes = MainActivity.MAX_SHARED_IMAGE_BYTES
        ) { temp ->
            val input = contentResolver.openInputStream(uri)
                ?: throw IllegalArgumentException("Unable to open shared image")
            input.use { source ->
                temp.outputStream().use { target ->
                    val buffer = ByteArray(16 * 1024)
                    var total = 0L
                    while (true) {
                        val read = source.read(buffer)
                        if (read < 0) break
                        total += read.toLong()
                        if (total > MainActivity.MAX_SHARED_IMAGE_BYTES) {
                            throw IllegalArgumentException("Shared image is too large")
                        }
                        target.write(buffer, 0, read)
                    }
                }
            }
        }
    }

    return mapOf(
        "path" to published.absolutePath,
        "name" to safeName,
        "size" to published.length(),
        "mimeType" to mimeType
    )
}

internal fun MainActivity.queryOpenableString(uri: Uri, column: String): String? {
    return try {
        contentResolver.query(uri, arrayOf(column), null, null, null)?.use { cursor ->
            val index = cursor.getColumnIndex(column)
            if (index >= 0 && cursor.moveToFirst()) cursor.getString(index) else null
        }
    } catch (_: Exception) { null }
}

internal fun MainActivity.queryOpenableLong(uri: Uri, column: String): Long? {
    return try {
        contentResolver.query(uri, arrayOf(column), null, null, null)?.use { cursor ->
            val index = cursor.getColumnIndex(column)
            if (index < 0 || !cursor.moveToFirst()) return@use null
            if (cursor.isNull(index)) null else cursor.getLong(index)
        }
    } catch (_: Exception) { null }
}

internal fun MainActivity.sanitizeSharedFileName(name: String): String {
    val sanitized = name.replace(Regex("[^A-Za-z0-9._-]"), "_")
        .trim('_', '.', '-')
    return sanitized.ifBlank { "shared-image" }
}

internal fun MainActivity.extensionForMime(mimeType: String): String {
    return when (mimeType.lowercase()) {
        "image/jpeg", "image/jpg" -> ".jpg"
        "image/gif" -> ".gif"
        "image/webp" -> ".webp"
        else -> ".png"
    }
}

internal fun MainActivity.cleanupOldSharedIntentCache() {
    val cutoff = System.currentTimeMillis() - MainActivity.SHARED_INTENT_CACHE_TTL_MS
    val dir = File(cacheDir, MainActivity.SHARED_INTENT_CACHE_DIR)
    if (!dir.exists()) return
    try {
        dir.listFiles()?.forEach { file ->
            val modified = file.lastModified()
            if (file.isFile && modified > 0 && modified < cutoff) {
                file.delete()
            }
        }
    } catch (_: Exception) {
    }
}

