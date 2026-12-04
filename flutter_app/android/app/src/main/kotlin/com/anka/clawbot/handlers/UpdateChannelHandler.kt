package com.anka.clawbot

import android.content.ClipData
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

internal fun MainActivity.handleUpdateMethod(
    call: MethodCall,
    result: MethodChannel.Result,
): Boolean {
    when (call.method) {
        "getUpdateCacheDir" -> {
            try {
                val dir = File(cacheDir, "updates").apply { mkdirs() }
                result.success(dir.canonicalPath)
            } catch (e: Throwable) {
                result.error("UPDATE_CACHE_ERROR", e.message, null)
            }
        }
        "canRequestPackageInstalls" -> {
            try {
                val allowed = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    packageManager.canRequestPackageInstalls()
                } else {
                    true
                }
                result.success(allowed)
            } catch (_: Throwable) {
                result.success(false)
            }
        }
        "openUnknownAppSourcesSettings" -> {
            try {
                val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    Intent(
                        Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                        Uri.parse("package:$packageName")
                    )
                } else {
                    Intent(
                        Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.parse("package:$packageName")
                    )
                }
                startActivity(intent)
                result.success(true)
            } catch (_: Throwable) {
                try {
                    val fallback = Intent(
                        Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.parse("package:$packageName")
                    )
                    startActivity(fallback)
                    result.success(true)
                } catch (e: Throwable) {
                    result.error("SETTINGS_ERROR", e.message, null)
                }
            }
        }
        "handoffVerifiedApk" -> {
            val path = call.argument<String>("path")
            val expectedSize = call.argument<Number>("size")?.toLong()
            val expectedSha256 = call.argument<String>("sha256")
            if (path == null || expectedSize == null || expectedSha256 == null) {
                result.error("INVALID_ARGS", "verified APK metadata required", null)
            } else {
                try {
                    val file = verifiedUpdateApk(path, expectedSize, expectedSha256)
                    val intentPlan = VerifiedApkUpdate.intentPlan(
                        applicationContext.packageName
                    )
                    val uri = FileProvider.getUriForFile(
                        this,
                        intentPlan.authority,
                        file
                    )
                    // Verify the registered UpdateFileProvider can actually resolve and open
                    // the URI via ContentResolver before handing off to PackageInstaller.
                    contentResolver.openAssetFileDescriptor(uri, "r")?.use { afd ->
                        val afdLength = afd.length
                        if (afdLength >= 0L && afdLength != expectedSize) {
                            throw IllegalStateException(
                                "update provider size mismatch ($afdLength != $expectedSize)"
                            )
                        }
                    } ?: throw IllegalStateException(
                        "update provider returned null descriptor"
                    )
                    val installIntent = Intent(Intent.ACTION_VIEW).apply {
                        setDataAndType(uri, intentPlan.mimeType)
                        clipData = ClipData.newRawUri("apk", uri)
                        if (intentPlan.grantReadPermission) {
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    if (intentPlan.grantReadPermission) {
                        val handlers = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            packageManager.queryIntentActivities(
                                installIntent,
                                PackageManager.ResolveInfoFlags.of(
                                    PackageManager.MATCH_DEFAULT_ONLY.toLong()
                                )
                            )
                        } else {
                            @Suppress("DEPRECATION")
                            packageManager.queryIntentActivities(
                                installIntent,
                                PackageManager.MATCH_DEFAULT_ONLY
                            )
                        }
                        for (info in handlers) {
                            val targetPkg = info.activityInfo?.packageName ?: continue
                            if (targetPkg == applicationContext.packageName) continue
                            try {
                                grantUriPermission(
                                    targetPkg,
                                    uri,
                                    Intent.FLAG_GRANT_READ_URI_PERMISSION
                                )
                            } catch (_: Throwable) {
                                // Best-effort; FLAG_GRANT_READ_URI_PERMISSION + ClipData remain active.
                            }
                        }
                    }
                    startActivity(installIntent)
                    result.success(true)
                } catch (_: android.content.ActivityNotFoundException) {
                    result.error(
                        "APK_HANDOFF_ERROR",
                        "system package installer unavailable",
                        null
                    )
                } catch (e: Throwable) {
                    result.error(
                        "APK_HANDOFF_ERROR",
                        e.message ?: "unable to hand off verified APK",
                        null
                    )
                }
            }
        }
        else -> return false
    }
    return true
}

internal fun MainActivity.verifiedUpdateApk(
    path: String,
    expectedSize: Long,
    expectedSha256: String
): File {
    return VerifiedApkUpdate.verify(
        path,
        File(cacheDir, "updates"),
        expectedSize,
        expectedSha256
    )
}

