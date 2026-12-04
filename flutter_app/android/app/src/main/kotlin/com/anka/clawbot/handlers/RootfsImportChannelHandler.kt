package com.anka.clawbot

import android.content.ContentValues
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.util.Log
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID

internal fun MainActivity.handleRootfsImportMethod(
    call: MethodCall,
    result: MethodChannel.Result,
    filesDir: String,
): Boolean {
    when (call.method) {
        "getFilesDir" -> result.success(filesDir)
        "logDiag" -> {
            val msg = call.argument<String>("message")?.trim().orEmpty()
            val reset = call.argument<Boolean>("reset") ?: false
            if (msg.isNotEmpty()) {
                val bounded = msg.take(1500)
                Log.w("ClawChatDiag", bounded)
                try {
                    val extDir = getExternalFilesDir(null)
                    if (extDir != null) {
                        extDir.mkdirs()
                        val diagFile = File(extDir, "codex_diag.log")
                        val line = "${System.currentTimeMillis()} $bounded\n"
                        if (reset || diagFile.length() > 65536L) {
                            diagFile.writeText(line)
                        } else {
                            diagFile.appendText(line)
                        }
                    }
                } catch (_: Throwable) {}
            }
            result.success(true)
        }
        "readDiagLog" -> {
            try {
                val extDir = getExternalFilesDir(null)
                val diagFile = if (extDir != null) File(extDir, "codex_diag.log") else null
                if (diagFile != null && diagFile.exists() && diagFile.isFile) {
                    val raw = diagFile.readText(Charsets.UTF_8)
                    result.success(if (raw.length > 32768) raw.takeLast(32768) else raw)
                } else {
                    result.success("")
                }
            } catch (_: Throwable) {
                result.success("")
            }
        }
        "saveImageToGallery" -> {
            val bytes = call.argument<ByteArray>("bytes")
            val rawName = call.argument<String>("fileName")?.trim().orEmpty()
            val mimeType = call.argument<String>("mimeType")?.trim().orEmpty()
                .ifEmpty { "image/png" }
            if (bytes == null || bytes.isEmpty() || bytes.size > 20 * 1024 * 1024) {
                result.error("INVALID_ARGS", "Valid image bytes required", null)
            } else {
                val safeName = rawName
                    .replace(Regex("[^a-zA-Z0-9._-]"), "_")
                    .ifEmpty { "clawchat_${System.currentTimeMillis()}.png" }
                secureImportExecutor.execute {
                    try {
                        val values = ContentValues().apply {
                            put(MediaStore.Images.Media.DISPLAY_NAME, safeName)
                            put(MediaStore.Images.Media.MIME_TYPE, mimeType)
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                put(
                                    MediaStore.Images.Media.RELATIVE_PATH,
                                    "${Environment.DIRECTORY_PICTURES}/ClawChat"
                                )
                                put(MediaStore.Images.Media.IS_PENDING, 1)
                            }
                        }
                        val resolver = contentResolver
                        val uri = resolver.insert(
                            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                            values
                        ) ?: throw IllegalStateException("MediaStore insert returned null")
                        try {
                            resolver.openOutputStream(uri)?.use { out ->
                                out.write(bytes)
                                out.flush()
                            } ?: throw IllegalStateException("Failed to open gallery stream")
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                val done = ContentValues().apply {
                                    put(MediaStore.Images.Media.IS_PENDING, 0)
                                }
                                resolver.update(uri, done, null, null)
                            }
                        } catch (e: Throwable) {
                            try { resolver.delete(uri, null, null) } catch (_: Throwable) {}
                            throw e
                        }
                        safeRunOnUiThread {
                            result.success(
                                mapOf(
                                    "saved" to true,
                                    "displayName" to safeName,
                                    "path" to "Pictures/ClawChat/$safeName"
                                )
                            )
                        }
                    } catch (e: Throwable) {
                        safeRunOnUiThread {
                            result.error("GALLERY_SAVE_FAILED", e.message ?: "Save failed", null)
                        }
                    }
                }
            }
        }
        "stagePickedContentUri" -> {
            val uri = call.argument<String>("uri")
            val displayName = call.argument<String>("displayName")
            val maxBytes = call.argument<Number>("maxBytes")?.toLong()
            if (uri == null || displayName == null || maxBytes == null ||
                !uri.startsWith("content://") || displayName.isBlank() ||
                displayName.length > 256 ||
                !PickedContentLimits.isValidLimit(maxBytes)) {
                result.error(
                    PickedContentLimits.ERROR_INVALID,
                    "picked content arguments required",
                    null
                )
            } else {
                secureImportExecutor.execute {
                    try {
                        val path = stagePickedContentUri(uri, displayName, maxBytes)
                        safeRunOnUiThread { result.success(path) }
                    } catch (tooLarge: PickedContentTooLargeException) {
                        // The size error carries the numbers so Dart can
                        // show "too large (60.0MB, limit 50.0MB)".
                        safeRunOnUiThread {
                            result.error(
                                PickedContentLimits.ERROR_TOO_LARGE,
                                "picked content exceeds the size limit",
                                mapOf(
                                    PickedContentLimits.DETAIL_LIMIT_BYTES to
                                        tooLarge.limitBytes,
                                    PickedContentLimits.DETAIL_ACTUAL_BYTES to
                                        tooLarge.actualBytes
                                )
                            )
                        }
                    } catch (error: Throwable) {
                        safeRunOnUiThread {
                            result.error(
                                PickedContentLimits.ERROR_UNAVAILABLE,
                                "unable to stage picked content",
                                mapOf(
                                    PickedContentLimits.DETAIL_ACTUAL_BYTES to
                                        null
                                )
                            )
                        }
                    }
                }
            }
        }
        "discardPickedContentCache" -> {
            deletePickedContentCache(call.argument<String>("path"))
            result.success(true)
        }
        "importHostFileToWorkspace" -> {
            val path = call.argument<String>("path")
            val destinationPath = call.argument<String>("destinationPath")
            val allowedRoot = call.argument<String>("allowedRoot")
            val operationId = call.argument<String>("operationId")
            val requestedMaxBytes = call.argument<Number>("maxBytes")?.toLong()
            val maxBytes = requestedMaxBytes?.coerceAtMost(50L * 1024L * 1024L)
            if (path == null || destinationPath == null || allowedRoot == null ||
                operationId == null || !operationId.matches(Regex("^[a-f0-9]{32}$")) ||
                maxBytes == null || maxBytes < 0L) {
                result.error("INVALID_ARGS", "secure import arguments required", null)
            } else {
                secureImportExecutor.execute {
                    try {
                        if (allowedRoot != "/root/workspace/uploads" ||
                            !destinationPath.startsWith("root/workspace/uploads/")) {
                            throw SecurityException("invalid workspace import destination")
                        }
                        val finalName = destinationPath.removePrefix("root/workspace/uploads/")
                        if (finalName.isEmpty() || finalName.contains('/')) {
                            throw SecurityException("invalid workspace import filename")
                        }
                        val uploadsPath = bootstrapManager.prepareWorkspaceUploadsDirectory()
                        val metadata = SecureImportNative.importHostFile(
                            path,
                            uploadsPath,
                            finalName,
                            operationId,
                            maxBytes
                        )
                        safeRunOnUiThread {
                            result.success(
                                mapOf(
                                    "storedPath" to "/$destinationPath",
                                    "size" to metadata[0].toLong(),
                                    "sha256" to metadata[1],
                                    "sourceIdentity" to metadata[2]
                                )
                            )
                        }
                    } catch (_: Throwable) {
                        safeRunOnUiThread {
                            result.error("FILE_IMPORT_ERROR", "unable to securely import source", null)
                        }
                    }
                }
            }
        }
        "cancelImportOperation" -> {
            val operationId = call.argument<String>("operationId")
            if (operationId == null) {
                result.error("INVALID_ARGS", "operationId required", null)
            } else {
                try { SecureImportNative.cancelOperation(operationId) } catch (_: Throwable) {}
                processManager.cancelOperation(operationId)
                result.success(true)
            }
        }
        "finishImportOperation" -> {
            val operationId = call.argument<String>("operationId")
            if (operationId == null) {
                result.error("INVALID_ARGS", "operationId required", null)
            } else {
                try { SecureImportNative.finishOperation(operationId) } catch (_: Throwable) {}
                processManager.finishOperation(operationId)
                result.success(true)
            }
        }
        "acknowledgeHostFileImport" -> {
            val operationId = call.argument<String>("operationId")
            val storedPath = call.argument<String>("storedPath")
            val expectedSize = call.argument<Number>("size")?.toLong()
            val expectedSha256 = call.argument<String>("sha256")
            if (operationId == null || storedPath == null ||
                expectedSize == null || expectedSha256 == null ||
                !storedPath.startsWith("/root/workspace/uploads/")) {
                result.error("INVALID_ARGS", "import acknowledgement required", null)
            } else {
                secureImportExecutor.execute {
                    try {
                        val finalName = storedPath.removePrefix("/root/workspace/uploads/")
                        if (finalName.isEmpty() || finalName.contains('/')) {
                            throw SecurityException("invalid acknowledgement filename")
                        }
                        val uploadsPath = bootstrapManager.prepareWorkspaceUploadsDirectory()
                        SecureImportNative.acknowledgeImport(
                            uploadsPath,
                            finalName,
                            operationId,
                            expectedSize,
                            expectedSha256
                        )
                        safeRunOnUiThread { result.success(true) }
                    } catch (_: Throwable) {
                        safeRunOnUiThread {
                            result.error("IMPORT_ACK_ERROR", "unable to acknowledge import", null)
                        }
                    }
                }
            }
        }
        "discardHostFileImport" -> {
            val operationId = call.argument<String>("operationId")
            val storedPath = call.argument<String>("storedPath")
            val expectedSize = call.argument<Number>("size")?.toLong()
            val expectedSha256 = call.argument<String>("sha256")
            if (operationId == null || storedPath == null || expectedSize == null ||
                expectedSha256 == null ||
                !storedPath.startsWith("/root/workspace/uploads/")) {
                result.error("INVALID_ARGS", "import discard receipt required", null)
            } else {
                secureImportExecutor.execute {
                    try {
                        val finalName = storedPath.removePrefix("/root/workspace/uploads/")
                        if (finalName.isEmpty() || finalName.contains('/')) {
                            throw SecurityException("invalid discard filename")
                        }
                        val uploadsPath = bootstrapManager.prepareWorkspaceUploadsDirectory()
                        SecureImportNative.discardImport(
                            uploadsPath,
                            finalName,
                            operationId,
                            expectedSize,
                            expectedSha256
                        )
                        safeRunOnUiThread { result.success(true) }
                    } catch (_: Throwable) {
                        safeRunOnUiThread {
                            result.error("IMPORT_DISCARD_ERROR", "unable to discard import", null)
                        }
                    }
                }
            }
        }
        "listPendingWorkspaceImports" -> {
            val requestedLimit = call.argument<Number>("limit")?.toInt() ?: 64
            val limit = requestedLimit.coerceIn(1, 64)
            secureImportExecutor.execute {
                try {
                    val uploadsPath = bootstrapManager.prepareWorkspaceUploadsDirectory()
                    val pending = SecureImportNative.listPendingImports(uploadsPath, limit)
                        .mapNotNull { encoded ->
                            val fields = encoded.split('\n')
                            if (fields.size != 4) return@mapNotNull null
                            val size = fields[2].toLongOrNull() ?: return@mapNotNull null
                            mapOf(
                                "operationId" to fields[0],
                                "storedPath" to "/root/workspace/uploads/${fields[1]}",
                                "size" to size,
                                "sha256" to fields[3]
                            )
                        }
                    safeRunOnUiThread { result.success(pending) }
                } catch (_: Throwable) {
                    safeRunOnUiThread {
                        result.error("IMPORT_LIST_ERROR", "unable to list pending imports", null)
                    }
                }
            }
        }
        "readRootfsFileBounded" -> {
            val path = call.argument<String>("path")
            val allowedRoot = call.argument<String>("allowedRoot")
            val operationId = call.argument<String>("operationId")
            val requestedMax = call.argument<Number>("maxBytes")?.toLong()
            val maxBytes = requestedMax?.coerceAtMost(1024L * 1024L)
            if (path == null || allowedRoot == null || operationId == null ||
                maxBytes == null || maxBytes < 0L) {
                result.error("INVALID_ARGS", "bounded read arguments required", null)
            } else {
                secureImportExecutor.execute {
                    try {
                        val location = bootstrapManager.resolveStagedImportReadPath(
                            path,
                            allowedRoot
                        )
                        val bytes = SecureImportNative.readFileBounded(
                            location.rootPath,
                            location.relativePath,
                            operationId,
                            maxBytes
                        )
                        safeRunOnUiThread { result.success(bytes) }
                    } catch (_: Throwable) {
                        safeRunOnUiThread {
                            result.error("BOUNDED_READ_ERROR", "unable to securely read staged file", null)
                        }
                    }
                }
            }
        }
        "readRootfsFile" -> {
            val path = call.argument<String>("path")
            val allowedRoots = call.argument<List<String>>("allowedRoots") ?: listOf("/")
            if (path != null) {
                Thread {
                    try {
                        val content = bootstrapManager.readRootfsFile(path, allowedRoots)
                        safeRunOnUiThread { result.success(content) }
                    } catch (e: Exception) {
                        safeRunOnUiThread { result.error("ROOTFS_READ_ERROR", e.message, null) }
                    }
                }.start()
            } else {
                result.error("INVALID_ARGS", "path required", null)
            }
        }
        "listRootfsDirectory" -> {
            val path = call.argument<String>("path")
            val allowedRoots = call.argument<List<String>>("allowedRoots") ?: listOf("/")
            val maxEntries = call.argument<Number>("maxEntries")?.toInt()
                ?: RootfsDirectoryLister.DEFAULT_MAX_ENTRIES
            if (path.isNullOrBlank()) {
                result.error("INVALID_ARGS", "path required", null)
            } else {
                Thread {
                    try {
                        val listing = bootstrapManager.listRootfsDirectory(
                            path,
                            allowedRoots,
                            maxEntries
                        )
                        safeRunOnUiThread { result.success(listing) }
                    } catch (e: Exception) {
                        safeRunOnUiThread {
                            result.error("ROOTFS_LIST_ERROR", e.message, null)
                        }
                    }
                }.apply { isDaemon = true }.start()
            }
        }
        "readRootfsFileBytes" -> {
            val path = call.argument<String>("path")
            val allowedRoots = call.argument<List<String>>("allowedRoots") ?: listOf("/")
            val requestedMax = call.argument<Number>("maxBytes")?.toLong()
            val maxBytes = (requestedMax ?: MainActivity.MAX_TOOL_RESULT_IMAGE_BYTES)
                .coerceAtMost(MainActivity.MAX_TOOL_RESULT_IMAGE_BYTES)
            if (path != null && maxBytes > 0L) {
                Thread {
                    try {
                        val bytes = bootstrapManager.readRootfsFileBytes(
                            path,
                            allowedRoots,
                            maxBytes
                        ) { reason ->
                            // Classification only: which broker check
                            // refused the read. No file contents and no
                            // credentials are ever logged.
                            Log.w(
                                "ClawChatRootfsRead",
                                "read refused: $reason"
                            )
                        }
                        safeRunOnUiThread { result.success(bytes) }
                    } catch (e: Exception) {
                        safeRunOnUiThread { result.error("ROOTFS_READ_ERROR", e.message, null) }
                    }
                }.start()
            } else {
                result.error("INVALID_ARGS", "path required", null)
            }
        }
        "deleteRootfsFile" -> {
            val path = call.argument<String>("path")
            val allowedRoots = call.argument<List<String>>("allowedRoots") ?: listOf("/")
            if (path != null) {
                Thread {
                    try {
                        val deleted = bootstrapManager.deleteRootfsFile(path, allowedRoots)
                        safeRunOnUiThread { result.success(deleted) }
                    } catch (e: Exception) {
                        safeRunOnUiThread { result.error("ROOTFS_DELETE_ERROR", e.message, null) }
                    }
                }.start()
            } else {
                result.error("INVALID_ARGS", "path required", null)
            }
        }
        "writeRootfsFile" -> {
            val path = call.argument<String>("path")
            val content = call.argument<String>("content")
            val allowedRoots = call.argument<List<String>>("allowedRoots") ?: listOf("/")
            val createNew = call.argument<Boolean>("createNew") ?: false
            if (path != null && content != null) {
                Thread {
                    try {
                        // The broker's answer decides: with createNew a
                        // name that already exists is a refusal, and the
                        // caller retries with a fresh name instead of
                        // silently overwriting an earlier share.
                        val written = bootstrapManager.writeRootfsFile(
                            path,
                            content,
                            allowedRoots,
                            createNew
                        )
                        safeRunOnUiThread { result.success(written) }
                    } catch (e: Exception) {
                        safeRunOnUiThread { result.error("ROOTFS_WRITE_ERROR", e.message, null) }
                    }
                }.start()
            } else {
                result.error("INVALID_ARGS", "path and content required", null)
            }
        }
        "createRootfsDirectory" -> {
            val path = call.argument<String>("path")
            val allowedRoots = call.argument<List<String>>("allowedRoots") ?: listOf("/")
            if (path != null) {
                Thread {
                    try {
                        // Descriptor-relative mkdir-p inside the granted
                        // scope: the broker refuses linked components, so
                        // a swapped directory cannot redirect creation.
                        val created = bootstrapManager.createRootfsDirectory(
                            path,
                            allowedRoots
                        )
                        safeRunOnUiThread { result.success(created) }
                    } catch (e: Exception) {
                        safeRunOnUiThread {
                            result.error("ROOTFS_MKDIR_ERROR", e.message, null)
                        }
                    }
                }.apply { isDaemon = true }.start()
            } else {
                result.error("INVALID_ARGS", "path required", null)
            }
        }
        "writeRootfsBytes" -> {
            val path = call.argument<String>("path")
            val bytes = call.argument<ByteArray>("bytes")
            val allowedRoots = call.argument<List<String>>("allowedRoots") ?: listOf("/")
            val createNew = call.argument<Boolean>("createNew") ?: false
            if (path != null && bytes != null) {
                Thread {
                    try {
                        bootstrapManager.writeRootfsBytes(path, bytes, allowedRoots, createNew)
                        safeRunOnUiThread { result.success(true) }
                    } catch (e: Exception) {
                        safeRunOnUiThread { result.error("ROOTFS_WRITE_ERROR", e.message, null) }
                    }
                }.start()
            } else {
                result.error("INVALID_ARGS", "path and bytes required", null)
            }
        }
        "shareText" -> {
            val text = call.argument<String>("text") ?: ""
            val subject = call.argument<String>("subject") ?: "ClawChat"
            if (text.isBlank()) {
                result.error("INVALID_ARGS", "text required", null)
            } else {
                try {
                    val sendIntent = Intent(Intent.ACTION_SEND).apply {
                        type = "text/plain"
                        putExtra(Intent.EXTRA_TEXT, text)
                        putExtra(Intent.EXTRA_SUBJECT, subject)
                    }
                    startActivity(Intent.createChooser(sendIntent, subject))
                    result.success(true)
                } catch (e: Exception) {
                    result.error("SHARE_ERROR", e.message, null)
                }
            }
        }
        "openHtmlFile" -> {
            val path = call.argument<String>("path")
            if (path == null) {
                result.error("INVALID_ARGS", "path required", null)
            } else if (!isAppOwnedPath(path)) {
                result.error("INVALID_PATH", "path must be in app cache or files dir", null)
            } else {
                try {
                    val file = File(path)
                    val uri = FileProvider.getUriForFile(
                        this,
                        "${applicationContext.packageName}.fileprovider",
                        file
                    )
                    val viewIntent = Intent(Intent.ACTION_VIEW).apply {
                        setDataAndType(uri, "text/html")
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                    startActivity(Intent.createChooser(viewIntent, "Open HTML"))
                    result.success(true)
                } catch (e: Exception) {
                    result.error("OPEN_HTML_ERROR", e.message, null)
                }
            }
        }
        else -> return false
    }
    return true
}

internal fun MainActivity.cleanupPickedContentCache() {
    try {
        val directory = File(cacheDir, pickedContentCacheDirName)
        val cutoff = System.currentTimeMillis() - pickedContentMaxAgeMs
        directory.listFiles()?.forEach { file ->
            if (file.isFile && file.name.startsWith("picked_") &&
                file.lastModified() < cutoff) {
                file.delete()
            }
        }
    } catch (_: Exception) {
        // Cache cleanup is best effort and must not block app startup.
    }
}

internal fun MainActivity.deletePickedContentCache(path: String?) {
    if (path == null) return
    try {
        val root = File(cacheDir, pickedContentCacheDirName).canonicalFile
        val candidate = File(path).canonicalFile
        if (candidate.path.startsWith(root.path + File.separator) &&
            candidate.name.startsWith("picked_") && candidate.isFile) {
            candidate.delete()
        }
    } catch (_: Exception) {
        // Never allow an invalid caller path to escape the cache root.
    }
}

internal fun MainActivity.stagePickedContentUri(
    rawUri: String,
    displayName: String,
    maxBytes: Long,
): String {
    val uri = Uri.parse(rawUri)
    if (uri.scheme != "content" || uri.authority.isNullOrBlank() ||
        rawUri.length > 4096) {
        throw SecurityException("content URI required")
    }
    if (!PickedContentLimits.isValidLimit(maxBytes)) {
        throw IllegalArgumentException("invalid content limit")
    }
    val safeName = sanitizeSharedFileName(displayName).take(120)
    val declaredSize = queryOpenableLong(uri, OpenableColumns.SIZE)
    if (PickedContentLimits.exceedsDeclaredLimit(declaredSize, maxBytes)) {
        // Reject before opening the stream: nothing is copied, so the user
        // gets the size error and the cache stays clean.
        throw PickedContentTooLargeException(maxBytes, declaredSize)
    }
    val directory = File(cacheDir, pickedContentCacheDirName).apply {
        mkdirs()
    }
    val destination = File.createTempFile("picked_", "_$safeName", directory)
    var total = 0L
    try {
        val input = contentResolver.openInputStream(uri)
            ?: throw IllegalArgumentException("content cannot be opened")
        input.use { source ->
            destination.outputStream().use { target ->
                val buffer = ByteArray(16 * 1024)
                while (true) {
                    val read = source.read(buffer)
                    if (read < 0) break
                    if (read == 0) continue
                    total += read.toLong()
                    if (PickedContentLimits.exceedsStreamedLimit(total, maxBytes)) {
                        throw PickedContentTooLargeException(maxBytes, total)
                    }
                    target.write(buffer, 0, read)
                }
            }
        }
        return destination.absolutePath
    } catch (error: Throwable) {
        destination.delete()
        throw error
    }
}


internal fun MainActivity.isAppOwnedPath(path: String): Boolean {
    return try {
        val canonical = File(path).canonicalPath
        val cacheRoot = applicationContext.cacheDir.canonicalPath
        val filesRoot = applicationContext.filesDir.canonicalPath
        canonical == cacheRoot ||
            canonical.startsWith(cacheRoot + File.separator) ||
            canonical == filesRoot ||
            canonical.startsWith(filesRoot + File.separator)
    } catch (_: Exception) { false }
}

