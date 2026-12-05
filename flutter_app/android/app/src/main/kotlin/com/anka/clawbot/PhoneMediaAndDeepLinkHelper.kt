package com.anka.clawbot

import android.app.Activity
import android.app.SearchManager
import android.content.Context
import android.content.Intent
import android.media.AudioManager
import android.net.Uri
import android.os.SystemClock
import android.provider.MediaStore
import android.view.KeyEvent
import java.net.URLEncoder

/**
 * Pure JVM-testable policy for local music/media shortcuts and allowlisted
 * non-payment app deep links.
 */
internal object PhoneMediaAndDeepLinkPolicy {
    private val musicAliases = mapOf(
        "网易云音乐" to "com.netease.cloudmusic",
        "网易云" to "com.netease.cloudmusic",
        "网易" to "com.netease.cloudmusic",
        "netease" to "com.netease.cloudmusic",
        "netease cloud music" to "com.netease.cloudmusic",
        "cloudmusic" to "com.netease.cloudmusic",
        "qq音乐" to "com.tencent.qqmusic",
        "qq music" to "com.tencent.qqmusic",
        "qqmusic" to "com.tencent.qqmusic",
        "酷狗音乐" to "com.kugou.android",
        "酷狗" to "com.kugou.android",
        "kugou" to "com.kugou.android",
        "酷我音乐" to "cn.kuwo.player",
        "酷我" to "cn.kuwo.player",
        "kuwo" to "cn.kuwo.player",
        "汽水音乐" to "com.luna.music",
        "汽水" to "com.luna.music",
        "apple music" to "com.apple.android.music",
        "苹果音乐" to "com.apple.android.music",
        "spotify" to "com.spotify.music",
        "youtube music" to "com.google.android.apps.youtube.music",
        "yt music" to "com.google.android.apps.youtube.music",
        "哔哩哔哩" to "tv.danmaku.bili",
        "b站" to "tv.danmaku.bili",
        "bilibili" to "tv.danmaku.bili",
    )

    private val blockedSchemes = setOf(
        "file",
        "content",
        "intent",
        "javascript",
        "data",
        "tel",
        "sms",
        "smsto",
        "mms",
        "mailto",
        "market",
        "package",
        "android-app",
        "alipays",
        "alipay",
        "alipayqr",
        "upwrp",
        "unionpay",
        "cmbmobilebank",
        "icbc",
        "ccb",
        "boc",
        "abchina",
        "weixinpay",
    )

    private val allowedSchemes = setOf(
        "orpheus",
        "qqmusic",
        "kugou",
        "kuwo",
        "spotify",
        "bilibili",
        "amapuri",
        "baidumap",
        "qqmap",
        "weixin",
        "zhihu",
        "douyin",
        "snssdk1128",
        "xhsdiscover",
        "meituanwaimai",
        "imeituan",
        "dianping",
        "eleme",
        "taobao",
        "openapp.jdmobile",
        "pinduoduo",
        "weibo",
        "feishu",
        "lark",
        "dingtalk",
        "tg",
        "slack",
        "notion",
        "obsidian",
        "http",
        "https",
    )

    fun musicAppAliasToPackage(rawName: String?): String? {
        val normalized = rawName?.trim()?.lowercase()?.replace(Regex("\\s+"), " ") ?: return null
        if (normalized.isEmpty()) return null
        musicAliases[normalized]?.let { return it }
        return musicAliases.entries.firstOrNull { (alias, _) ->
            alias.length >= 3 && normalized.contains(alias)
        }?.value
    }

    fun buildKnownMusicSearchDeepLink(packageName: String, query: String): String? {
        val q = query.trim()
        if (q.isEmpty()) return null
        val encoded = URLEncoder.encode(q, "UTF-8").replace("+", "%20")
        return when (packageName.trim().lowercase()) {
            "com.netease.cloudmusic" -> "orpheus://search?keyword=$encoded"
            "com.spotify.music" -> "spotify:search:$encoded"
            "tv.danmaku.bili" -> "bilibili://search?keyword=$encoded"
            else -> null
        }
    }

    fun isAllowedDeepLinkUri(rawUri: String?): Pair<Boolean, String?> {
        val trimmed = rawUri?.trim() ?: return false to "Deep link URI is required."
        if (trimmed.isEmpty()) return false to "Deep link URI is required."
        if (trimmed.any { it.isISOControl() || it.isWhitespace() }) {
            return false to "Deep link URI must not contain whitespace or control characters."
        }
        val colonIdx = trimmed.indexOf(':')
        if (colonIdx <= 0) {
            return false to "Deep link URI is missing a valid scheme."
        }
        val scheme = trimmed.substring(0, colonIdx).lowercase()
        if (scheme in blockedSchemes) {
            return false to "Scheme '$scheme' is blocked for safety."
        }
        if (scheme !in allowedSchemes) {
            return false to "Scheme '$scheme' is not in the safe deep-link allowlist."
        }
        if (scheme == "weixin") {
            val lower = trimmed.lowercase()
            if (lower.contains("pay") || lower.contains("transfer") ||
                lower.contains("redpacket") || lower.contains("hongbao")
            ) {
                return false to "WeChat payment/transfer deep links are blocked for safety."
            }
        }
        return true to null
    }

    fun mapMediaCommandToKeyCode(command: String?): Int? {
        return when (command?.trim()?.lowercase()) {
            "play_pause", "toggle" -> KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE
            "play" -> KeyEvent.KEYCODE_MEDIA_PLAY
            "pause" -> KeyEvent.KEYCODE_MEDIA_PAUSE
            "next" -> KeyEvent.KEYCODE_MEDIA_NEXT
            "previous", "prev" -> KeyEvent.KEYCODE_MEDIA_PREVIOUS
            "stop" -> KeyEvent.KEYCODE_MEDIA_STOP
            else -> null
        }
    }
}

internal class PhoneMediaAndDeepLinkHelper(
    private val activity: Activity,
) {
    fun playMusic(params: Map<String, Any?>): Map<String, Any?> {
        val query = (params["query"] as? String)?.trim().orEmpty()
        if (query.isEmpty()) {
            return mapOf("ok" to false, "error" to "invalid_args", "message" to "query is required")
        }
        val requestedPkg = (params["packageName"] as? String)?.trim().orEmpty()
        val appName = (params["appName"] as? String)?.trim().orEmpty()
        val targetPkg = resolveTargetPackage(requestedPkg, appName)

        if (!targetPkg.isNullOrEmpty() && FloatingAssistLogic.isSensitivePackage(targetPkg)) {
            return mapOf(
                "ok" to false,
                "error" to "blocked_package",
                "message" to "Target package is restricted for privacy.",
            )
        }

        val pm = activity.packageManager
        // Tier 1: Standard Android MEDIA_PLAY_FROM_SEARCH intent.
        val searchIntent = Intent(MediaStore.INTENT_ACTION_MEDIA_PLAY_FROM_SEARCH).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            putExtra(SearchManager.QUERY, query)
            putExtra(MediaStore.EXTRA_MEDIA_FOCUS, "vnd.android.cursor.item/*")
            putExtra(MediaStore.EXTRA_MEDIA_TITLE, query)
            if (!targetPkg.isNullOrEmpty()) setPackage(targetPkg)
        }
        if (searchIntent.resolveActivity(pm) != null) {
            activity.startActivity(searchIntent)
            val arrival = if (!targetPkg.isNullOrEmpty()) ClawAccessibilityService.waitForPackageWindow(targetPkg) else emptyMap()
            return mapOf(
                "ok" to true,
                "mode" to "media_play_from_search",
                "packageName" to (targetPkg ?: ""),
                "query" to query,
            ) + arrival
        }

        // Tier 2: Known safe app search deep link (e.g. NetEase Cloud Music orpheus://search).
        if (!targetPkg.isNullOrEmpty()) {
            val deepLink = PhoneMediaAndDeepLinkPolicy.buildKnownMusicSearchDeepLink(targetPkg, query)
            if (deepLink != null) {
                val dlIntent = Intent(Intent.ACTION_VIEW, Uri.parse(deepLink)).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    setPackage(targetPkg)
                }
                if (dlIntent.resolveActivity(pm) != null) {
                    activity.startActivity(dlIntent)
                    val arrival = ClawAccessibilityService.waitForPackageWindow(targetPkg)
                    return mapOf(
                        "ok" to true,
                        "mode" to "deep_link",
                        "packageName" to targetPkg,
                        "query" to query,
                        "note" to "Opened app search view via deep link; use android_ui to tap play if playback did not start automatically.",
                    ) + arrival
                }
            }

            // Tier 3: Launch the requested music app so android_ui can search and play.
            val launchIntent = pm.getLaunchIntentForPackage(targetPkg)
            if (launchIntent != null) {
                launchIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                activity.startActivity(launchIntent)
                val arrival = ClawAccessibilityService.waitForPackageWindow(targetPkg)
                return mapOf(
                    "ok" to true,
                    "mode" to "launch_fallback",
                    "packageName" to targetPkg,
                    "query" to query,
                    "note" to "App does not handle direct media search intent; launched app so you can search and play with android_ui.",
                ) + arrival
            }
        }

        return mapOf(
            "ok" to false,
            "error" to "no_handler",
            "message" to "No matching music app found. Use phone_read listInstalledApps and phone_act launchApp.",
        )
    }

    fun mediaControl(params: Map<String, Any?>): Map<String, Any?> {
        val command = (params["command"] as? String)?.trim().orEmpty()
        val keyCode = PhoneMediaAndDeepLinkPolicy.mapMediaCommandToKeyCode(command)
            ?: return mapOf(
                "ok" to false,
                "error" to "invalid_command",
                "message" to "Unsupported command '$command'. Use play_pause, play, pause, next, previous, or stop.",
            )
        val audioManager = activity.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            ?: return mapOf("ok" to false, "error" to "no_audio_service", "message" to "AudioManager unavailable.")
        val now = SystemClock.uptimeMillis()
        audioManager.dispatchMediaKeyEvent(KeyEvent(now, now, KeyEvent.ACTION_DOWN, keyCode, 0))
        audioManager.dispatchMediaKeyEvent(KeyEvent(now, now, KeyEvent.ACTION_UP, keyCode, 0))
        return mapOf("ok" to true, "command" to command.lowercase())
    }

    fun openDeepLink(params: Map<String, Any?>): Map<String, Any?> {
        val rawUri = (params["uri"] as? String)?.trim().orEmpty()
        val (allowed, reason) = PhoneMediaAndDeepLinkPolicy.isAllowedDeepLinkUri(rawUri)
        if (!allowed) {
            return mapOf(
                "ok" to false,
                "error" to "blocked_scheme",
                "message" to (reason ?: "Deep link is not allowed."),
            )
        }
        val pkg = (params["packageName"] as? String)?.trim().orEmpty()
        if (pkg.isNotEmpty() && FloatingAssistLogic.isSensitivePackage(pkg)) {
            return mapOf(
                "ok" to false,
                "error" to "blocked_package",
                "message" to "Target package is restricted for privacy.",
            )
        }
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(rawUri)).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            if (pkg.isNotEmpty()) setPackage(pkg)
        }
        return if (intent.resolveActivity(activity.packageManager) != null) {
            activity.startActivity(intent)
            mapOf("ok" to true, "uri" to rawUri, "packageName" to pkg)
        } else {
            mapOf(
                "ok" to false,
                "error" to "no_handler",
                "message" to "No installed app can handle this deep link.",
            )
        }
    }

    private fun resolveTargetPackage(requestedPkg: String, appName: String): String? {
        val pm = activity.packageManager
        if (requestedPkg.isNotEmpty()) return requestedPkg
        if (appName.isEmpty()) return null

        val aliasPkg = PhoneMediaAndDeepLinkPolicy.musicAppAliasToPackage(appName)
        if (aliasPkg != null && pm.getLaunchIntentForPackage(aliasPkg) != null) {
            return aliasPkg
        }

        val needle = appName.lowercase()
        val mainIntent = Intent(Intent.ACTION_MAIN, null).apply {
            addCategory(Intent.CATEGORY_LAUNCHER)
        }
        val resolved = pm.queryIntentActivities(mainIntent, 0)
        return resolved.firstOrNull {
            it.loadLabel(pm).toString().trim().equals(needle, ignoreCase = true)
        }?.activityInfo?.packageName
            ?: resolved.firstOrNull {
                it.loadLabel(pm).toString().lowercase().contains(needle)
            }?.activityInfo?.packageName
    }
}
