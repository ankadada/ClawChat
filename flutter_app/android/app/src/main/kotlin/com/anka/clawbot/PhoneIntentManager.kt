package com.anka.clawbot

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.provider.AlarmClock
import android.provider.CalendarContract
import android.provider.ContactsContract
import android.provider.Settings
import android.provider.Telephony
import android.telephony.SmsManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class PhoneIntentManager(
    private val activity: Activity,
    private val isActivityResumed: () -> Boolean = { true },
) {

    fun dispatch(action: String, params: Map<String, Any?>): Map<String, Any?> {
        return try {
            when (action) {
                "setAlarm" -> setAlarm(params)
                "openWeb" -> openWeb(params)
                "dialPad" -> dialPad(params)
                "share" -> share(params)
                "mapsNavigate" -> mapsNavigate(params)
                "composeEmail" -> composeEmail(params)
                "openCamera" -> openCamera()
                "addCalendarEventIntent" -> addCalendarEventIntent(params)
                "insertCalendarEvent" -> insertCalendarEvent(params)
                "listCalendarEvents" -> listCalendarEvents(params)
                "listContacts" -> listContacts(params)
                "listSms" -> listSms(params)
                "getSms" -> getSms(params)
                "readClipboard" -> readClipboard()
                "writeClipboard" -> writeClipboard(params)
                "listInstalledApps" -> listInstalledApps(params)
                "listNotifications" -> ClawNotificationListenerService.listRecent(
                    activity,
                    query = (params["query"] as? String).orEmpty(),
                    packageName = (params["packageName"] as? String).orEmpty(),
                    limit = (params["limit"] as? Number)?.toInt() ?: 15,
                )
                "launchApp" -> launchApp(params)
                "playMusic" -> mediaAndDeepLink.playMusic(params)
                "mediaControl" -> mediaAndDeepLink.mediaControl(params)
                "openDeepLink" -> mediaAndDeepLink.openDeepLink(params)
                "openNotificationAccessSettings" -> startActivityChecked(
                    Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS),
                )
                "getDeviceInfo" -> getDeviceInfo()
                "callPhone" -> callPhone(params)
                "sendSms" -> sendSms(params)
                else -> error("Unknown action: $action")
            }
        } catch (e: SecurityException) {
            mapOf("ok" to false, "error" to "permission_denied", "message" to (e.message ?: "denied"))
        } catch (e: Exception) {
            mapOf("ok" to false, "error" to "exception", "message" to (e.message ?: "error"))
        }
    }

    private fun startActivityChecked(intent: Intent): Map<String, Any?> {
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return if (intent.resolveActivity(activity.packageManager) != null) {
            activity.startActivity(intent)
            mapOf("ok" to true)
        } else {
            mapOf("ok" to false, "error" to "no_handler", "message" to "No app can handle this intent")
        }
    }

    // ── L1: no-permission actions ──────────────────────────────────

    private fun setAlarm(p: Map<String, Any?>): Map<String, Any?> {
        val hour = (p["hour"] as? Number)?.toInt() ?: error("hour required")
        val minutes = (p["minutes"] as? Number)?.toInt() ?: 0
        val message = p["message"] as? String
        val skipUi = (p["skipUi"] as? Boolean) ?: true
        val intent = Intent(AlarmClock.ACTION_SET_ALARM).apply {
            putExtra(AlarmClock.EXTRA_HOUR, hour)
            putExtra(AlarmClock.EXTRA_MINUTES, minutes)
            putExtra(AlarmClock.EXTRA_SKIP_UI, skipUi)
            if (message != null) putExtra(AlarmClock.EXTRA_MESSAGE, message)
        }
        return startActivityChecked(intent)
    }

    private fun openWeb(p: Map<String, Any?>): Map<String, Any?> {
        val url = p["url"] as? String ?: error("url required")
        if (!url.startsWith("http://") && !url.startsWith("https://")) {
            return mapOf("ok" to false, "error" to "invalid_url")
        }
        return startActivityChecked(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
    }

    private fun dialPad(p: Map<String, Any?>): Map<String, Any?> {
        val number = validatePhoneNumber(p["number"] as? String ?: error("number required"))
        return startActivityChecked(Intent(Intent.ACTION_DIAL, Uri.parse("tel:$number")))
    }

    private fun share(p: Map<String, Any?>): Map<String, Any?> {
        val text = p["text"] as? String ?: error("text required")
        val subject = p["subject"] as? String
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_TEXT, text)
            if (subject != null) putExtra(Intent.EXTRA_SUBJECT, subject)
        }
        return startActivityChecked(Intent.createChooser(intent, "Share").apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        })
    }

    private fun mapsNavigate(p: Map<String, Any?>): Map<String, Any?> {
        val query = p["query"] as? String ?: error("query required")
        val uri = Uri.parse("geo:0,0?q=${Uri.encode(query)}")
        return startActivityChecked(Intent(Intent.ACTION_VIEW, uri))
    }

    private fun composeEmail(p: Map<String, Any?>): Map<String, Any?> {
        val to = p["to"] as? String
        val subject = p["subject"] as? String
        val body = p["body"] as? String
        val intent = Intent(Intent.ACTION_SENDTO).apply {
            data = Uri.parse("mailto:")
            if (to != null) putExtra(Intent.EXTRA_EMAIL, arrayOf(to))
            if (subject != null) putExtra(Intent.EXTRA_SUBJECT, subject)
            if (body != null) putExtra(Intent.EXTRA_TEXT, body)
        }
        return startActivityChecked(intent)
    }

    private fun openCamera(): Map<String, Any?> {
        return startActivityChecked(Intent("android.media.action.STILL_IMAGE_CAMERA"))
    }

    private fun addCalendarEventIntent(p: Map<String, Any?>): Map<String, Any?> {
        val title = p["title"] as? String ?: error("title required")
        val begin = (p["beginMillis"] as? Number)?.toLong()
        val end = (p["endMillis"] as? Number)?.toLong()
        val location = p["location"] as? String
        val description = p["description"] as? String
        val intent = Intent(Intent.ACTION_INSERT).apply {
            data = CalendarContract.Events.CONTENT_URI
            putExtra(CalendarContract.Events.TITLE, title)
            if (begin != null) putExtra(CalendarContract.EXTRA_EVENT_BEGIN_TIME, begin)
            if (end != null) putExtra(CalendarContract.EXTRA_EVENT_END_TIME, end)
            if (location != null) putExtra(CalendarContract.Events.EVENT_LOCATION, location)
            if (description != null) putExtra(CalendarContract.Events.DESCRIPTION, description)
        }
        return startActivityChecked(intent)
    }

    // ── Phone number validation ─────────────────────────────────────

    private fun validatePhoneNumber(number: String): String {
        // Strip everything except digits, allow at most one leading +
        val digits = number.replace(Regex("[^0-9]"), "")
        val hasPlus = number.trimStart().startsWith("+")
        val cleaned = if (hasPlus) "+$digits" else digits
        if (digits.length < 3 || digits.length > 15) error("Invalid phone number length")
        return cleaned
    }

    // ── L2: dangerous permissions, requested at use time ───────────
    //
    // Permission flow: ensurePermission() calls ActivityCompat.requestPermissions()
    // which is fire-and-forget from the native side. When a permission is not yet
    // granted, the function returns a map with "error" = "permission_required".
    // The Dart/Flutter side should show an appropriate message and retry the call
    // after the user grants the permission in the system dialog.

    private fun ensurePermission(perm: String): PermissionAskResult {
        val granted = ContextCompat.checkSelfPermission(activity, perm) ==
            PackageManager.PERMISSION_GRANTED
        val showRationale = ActivityCompat.shouldShowRequestPermissionRationale(activity, perm)
        val result = permissionRequests.classify(perm, granted, showRationale)
        if (result == PermissionAskResult.REQUESTED && permissionRequests.shouldRequest(perm)) {
            // Ask once per permission per activity lifetime. Re-prompting on every
            // tool call would loop the system dialog and is never useful.
            activity.runOnUiThread {
                ActivityCompat.requestPermissions(activity, arrayOf(perm), PERMISSION_REQUEST)
            }
        }
        return result
    }

    /**
     * The stable, actionable result for a permission that is not granted.
     *
     * A permanently denied permission can only be restored in Settings, so it
     * gets its own error code and `settingsRequired` flag instead of pretending
     * another dialog will appear. `requestedRunId` binds the guidance to the
     * run that hit the denial (the run-scoped explanation the user sees).
     */
    private fun permissionError(
        perm: String,
        result: PermissionAskResult,
        runAttemptId: String?,
    ): Map<String, Any?> {
        val short = perm.substringAfterLast('.')
        val base = mapOf<String, Any?>(
            "ok" to false,
            "permission" to short,
            if (runAttemptId.isNullOrEmpty()) "message" to null else "runAttemptId" to runAttemptId,
        ).filterValues { it != null }
        return if (result == PermissionAskResult.PERMANENTLY_DENIED) {
            base + mapOf(
                "error" to "permission_permanently_denied",
                "settingsRequired" to true,
                "message" to
                    "Permission $short was denied and the system will not ask again. " +
                    "Open Settings > Apps > ClawChat > Permissions, allow it, then retry.",
            )
        } else {
            base + mapOf(
                "error" to "permission_required",
                "message" to "Permission $short requested. Grant it and retry this call.",
            )
        }
    }

    private fun insertCalendarEvent(p: Map<String, Any?>): Map<String, Any?> {
        val writeCalendarAsk = ensurePermission(Manifest.permission.WRITE_CALENDAR)
        if (writeCalendarAsk != PermissionAskResult.GRANTED) {
            return permissionError(Manifest.permission.WRITE_CALENDAR, writeCalendarAsk, p["runAttemptId"] as? String)
        }
        val title = p["title"] as? String ?: error("title required")
        val begin = (p["beginMillis"] as? Number)?.toLong() ?: error("beginMillis required")
        val end = (p["endMillis"] as? Number)?.toLong() ?: (begin + 3600_000L)
        val calendarId = (p["calendarId"] as? Number)?.toLong() ?: pickDefaultCalendarId()
        ?: return mapOf("ok" to false, "error" to "no_calendar", "message" to "No calendar account configured")
        val values = ContentValues().apply {
            put(CalendarContract.Events.DTSTART, begin)
            put(CalendarContract.Events.DTEND, end)
            put(CalendarContract.Events.TITLE, title)
            (p["description"] as? String)?.let { put(CalendarContract.Events.DESCRIPTION, it) }
            (p["location"] as? String)?.let { put(CalendarContract.Events.EVENT_LOCATION, it) }
            put(CalendarContract.Events.CALENDAR_ID, calendarId)
            put(CalendarContract.Events.EVENT_TIMEZONE, TimeZone.getDefault().id)
        }
        val uri = activity.contentResolver.insert(CalendarContract.Events.CONTENT_URI, values)
        val id = uri?.let { ContentUris.parseId(it) }
        return mapOf("ok" to (id != null), "eventId" to id)
    }

    private fun pickDefaultCalendarId(): Long? {
        val cursor = activity.contentResolver.query(
            CalendarContract.Calendars.CONTENT_URI,
            arrayOf(CalendarContract.Calendars._ID, CalendarContract.Calendars.IS_PRIMARY),
            null, null, null
        ) ?: return null
        cursor.use {
            var fallback: Long? = null
            while (it.moveToNext()) {
                val id = it.getLong(0)
                val primary = it.getInt(1)
                if (primary == 1) return id
                if (fallback == null) fallback = id
            }
            return fallback
        }
    }

    private fun listCalendarEvents(p: Map<String, Any?>): Map<String, Any?> {
        val readCalendarAsk = ensurePermission(Manifest.permission.READ_CALENDAR)
        if (readCalendarAsk != PermissionAskResult.GRANTED) {
            return permissionError(Manifest.permission.READ_CALENDAR, readCalendarAsk, p["runAttemptId"] as? String)
        }
        val start = (p["startMillis"] as? Number)?.toLong() ?: startOfTodayMillis()
        val end = (p["endMillis"] as? Number)?.toLong() ?: (start + 7L * 24 * 3600_000L)
        val limit = ((p["limit"] as? Number)?.toInt() ?: 20).coerceIn(1, 50)
        val cursor = activity.contentResolver.query(
            CalendarContract.Events.CONTENT_URI,
            arrayOf(
                CalendarContract.Events._ID,
                CalendarContract.Events.TITLE,
                CalendarContract.Events.DTSTART,
                CalendarContract.Events.DTEND,
                CalendarContract.Events.EVENT_LOCATION,
                CalendarContract.Events.DESCRIPTION,
                CalendarContract.Events.ALL_DAY,
            ),
            "${CalendarContract.Events.DTSTART} >= ? AND ${CalendarContract.Events.DTSTART} <= ?",
            arrayOf(start.toString(), end.toString()),
            "${CalendarContract.Events.DTSTART} ASC"
        ) ?: return mapOf("ok" to false, "error" to "query_failed")
        val events = mutableListOf<Map<String, Any?>>()
        cursor.use {
            while (it.moveToNext() && events.size < limit) {
                events.add(mapOf(
                    "id" to it.getLong(0),
                    "title" to it.getString(1),
                    "beginMillis" to it.getLong(2),
                    "endMillis" to it.getLong(3),
                    "location" to it.getString(4),
                    "description" to it.getString(5),
                    "allDay" to (it.getInt(6) == 1),
                ))
            }
        }
        return mapOf("ok" to true, "events" to events)
    }

    private fun startOfTodayMillis(): Long {
        val calendar = Calendar.getInstance()
        calendar.set(Calendar.HOUR_OF_DAY, 0)
        calendar.set(Calendar.MINUTE, 0)
        calendar.set(Calendar.SECOND, 0)
        calendar.set(Calendar.MILLISECOND, 0)
        return calendar.timeInMillis
    }

    private fun listSms(p: Map<String, Any?>): Map<String, Any?> {
        val readSmsAsk = ensurePermission(Manifest.permission.READ_SMS)
        if (readSmsAsk != PermissionAskResult.GRANTED) {
            return permissionError(Manifest.permission.READ_SMS, readSmsAsk, p["runAttemptId"] as? String)
        }
        val box = (p["box"] as? String)?.lowercase() ?: "inbox"
        val uri = when (box) {
            "sent" -> Telephony.Sms.Sent.CONTENT_URI
            "all" -> Telephony.Sms.CONTENT_URI
            else -> Telephony.Sms.Inbox.CONTENT_URI
        }
        val clauses = mutableListOf<String>()
        val args = mutableListOf<String>()
        (p["threadId"] as? Number)?.toLong()?.let {
            clauses.add("${Telephony.Sms.THREAD_ID} = ?"); args.add(it.toString())
        }
        (p["address"] as? String)?.trim()?.takeIf { it.isNotEmpty() }?.let {
            clauses.add("${Telephony.Sms.ADDRESS} = ?"); args.add(it)
        }
        (p["query"] as? String)?.trim()?.takeIf { it.isNotEmpty() }?.let {
            clauses.add("${Telephony.Sms.BODY} LIKE ?"); args.add("%$it%")
        }
        (p["startMillis"] as? Number)?.toLong()?.let {
            clauses.add("${Telephony.Sms.DATE} >= ?"); args.add(it.toString())
        }
        (p["endMillis"] as? Number)?.toLong()?.let {
            clauses.add("${Telephony.Sms.DATE} <= ?"); args.add(it.toString())
        }
        val limit = ((p["limit"] as? Number)?.toInt() ?: 20).coerceIn(1, 50)
        val cursor = activity.contentResolver.query(
            uri,
            arrayOf(
                Telephony.Sms._ID,
                Telephony.Sms.THREAD_ID,
                Telephony.Sms.ADDRESS,
                Telephony.Sms.DATE,
                Telephony.Sms.BODY,
            ),
            clauses.takeIf { it.isNotEmpty() }?.joinToString(" AND "),
            args.takeIf { it.isNotEmpty() }?.toTypedArray(),
            "${Telephony.Sms.DATE} DESC"
        ) ?: return mapOf("ok" to false, "error" to "query_failed")
        val messages = mutableListOf<Map<String, Any?>>()
        cursor.use {
            while (it.moveToNext() && messages.size < limit) {
                val body = it.getString(4) ?: ""
                messages.add(mapOf(
                    "id" to it.getLong(0),
                    "threadId" to it.getLong(1),
                    "address" to it.getString(2),
                    "dateMillis" to it.getLong(3),
                    "box" to box,
                    "snippet" to body.take(280),
                ))
            }
        }
        return mapOf("ok" to true, "messages" to messages)
    }

    private fun getSms(p: Map<String, Any?>): Map<String, Any?> {
        val readSmsAsk = ensurePermission(Manifest.permission.READ_SMS)
        if (readSmsAsk != PermissionAskResult.GRANTED) {
            return permissionError(Manifest.permission.READ_SMS, readSmsAsk, p["runAttemptId"] as? String)
        }
        val id = (p["id"] as? Number)?.toLong()
            ?: return mapOf("ok" to false, "error" to "invalid_args", "message" to "id required")
        val cursor = activity.contentResolver.query(
            Telephony.Sms.CONTENT_URI,
            arrayOf(
                Telephony.Sms._ID,
                Telephony.Sms.THREAD_ID,
                Telephony.Sms.ADDRESS,
                Telephony.Sms.DATE,
                Telephony.Sms.BODY,
                Telephony.Sms.TYPE,
            ),
            "${Telephony.Sms._ID} = ?",
            arrayOf(id.toString()),
            null
        ) ?: return mapOf("ok" to false, "error" to "query_failed")
        cursor.use {
            if (!it.moveToFirst()) return mapOf("ok" to false, "error" to "not_found")
            val body = it.getString(4) ?: ""
            val box = when (it.getInt(5)) {
                1 -> "inbox"
                2 -> "sent"
                else -> "all"
            }
            return mapOf(
                "ok" to true,
                "message" to mapOf(
                    "id" to it.getLong(0),
                    "threadId" to it.getLong(1),
                    "address" to it.getString(2),
                    "dateMillis" to it.getLong(3),
                    "box" to box,
                    "snippet" to body.take(280),
                    "body" to body.take(4000),
                ),
            )
        }
    }

    private fun listContacts(p: Map<String, Any?>): Map<String, Any?> {
        val readContactsAsk = ensurePermission(Manifest.permission.READ_CONTACTS)
        if (readContactsAsk != PermissionAskResult.GRANTED) {
            return permissionError(Manifest.permission.READ_CONTACTS, readContactsAsk, p["runAttemptId"] as? String)
        }
        val query = (p["query"] as? String)?.takeIf { it.isNotBlank() }
        val limit = (((p["limit"] as? Number)?.toInt() ?: 50)).coerceIn(1, 50)
        val selection: String?
        val selectionArgs: Array<String>?
        if (query != null) {
            selection = "${ContactsContract.Contacts.DISPLAY_NAME} LIKE ?"
            selectionArgs = arrayOf("%$query%")
        } else {
            selection = null; selectionArgs = null
        }
        val cursor = activity.contentResolver.query(
            ContactsContract.Contacts.CONTENT_URI,
            arrayOf(
                ContactsContract.Contacts._ID,
                ContactsContract.Contacts.DISPLAY_NAME,
                ContactsContract.Contacts.HAS_PHONE_NUMBER,
            ),
            selection, selectionArgs,
            "${ContactsContract.Contacts.DISPLAY_NAME} ASC"
        ) ?: return mapOf("ok" to false, "error" to "query_failed")
        val contacts = mutableListOf<Map<String, Any?>>()
        cursor.use {
            while (it.moveToNext() && contacts.size < limit) {
                val id = it.getLong(0)
                val name = it.getString(1) ?: continue
                val hasPhone = it.getInt(2) > 0
                val phones = if (hasPhone) readPhones(id) else emptyList()
                contacts.add(mapOf("id" to id, "name" to name, "phones" to phones))
            }
        }
        return mapOf("ok" to true, "contacts" to contacts)
    }

    private fun readPhones(contactId: Long): List<String> {
        val cursor = activity.contentResolver.query(
            ContactsContract.CommonDataKinds.Phone.CONTENT_URI,
            arrayOf(ContactsContract.CommonDataKinds.Phone.NUMBER),
            "${ContactsContract.CommonDataKinds.Phone.CONTACT_ID} = ?",
            arrayOf(contactId.toString()), null
        ) ?: return emptyList()
        val phones = mutableListOf<String>()
        cursor.use { while (it.moveToNext()) phones.add(it.getString(0)) }
        return phones
    }

    // ── L3: high-risk; gated by app-level setting in Dart layer ────

    private fun callPhone(p: Map<String, Any?>): Map<String, Any?> {
        val callPhoneAsk = ensurePermission(Manifest.permission.CALL_PHONE)
        if (callPhoneAsk != PermissionAskResult.GRANTED) {
            return permissionError(Manifest.permission.CALL_PHONE, callPhoneAsk, p["runAttemptId"] as? String)
        }
        val number = validatePhoneNumber(p["number"] as? String ?: error("number required"))
        val intent = Intent(Intent.ACTION_CALL, Uri.parse("tel:$number"))
        return startActivityChecked(intent)
    }

    private fun sendSms(p: Map<String, Any?>): Map<String, Any?> {
        val sendSmsAsk = ensurePermission(Manifest.permission.SEND_SMS)
        if (sendSmsAsk != PermissionAskResult.GRANTED) {
            return permissionError(Manifest.permission.SEND_SMS, sendSmsAsk, p["runAttemptId"] as? String)
        }
        val number = validatePhoneNumber(p["number"] as? String ?: error("number required"))
        val body = p["body"] as? String ?: error("body required")
        if (!confirmSmsSend(number, body)) {
            return mapOf("ok" to false, "error" to "cancelled", "message" to "SMS send cancelled by user")
        }
        val sm = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            activity.getSystemService(SmsManager::class.java)!!
        } else {
            @Suppress("DEPRECATION")
            SmsManager.getDefault()
        }
        val parts = sm.divideMessage(body)
        sm.sendMultipartTextMessage(number, null, parts, null, null)
        return mapOf("ok" to true, "parts" to parts.size)
    }

    private fun confirmSmsSend(number: String, body: String): Boolean {
        if (!canShowConfirmationDialog()) {
            return false
        }
        val latch = CountDownLatch(1)
        var approved = false
        activity.runOnUiThread {
            if (!canShowConfirmationDialog()) {
                latch.countDown()
                return@runOnUiThread
            }
            AlertDialog.Builder(activity)
                .setTitle("确认发送短信")
                .setMessage("收件人：$number\n\n内容：\n$body")
                .setNegativeButton("取消") { dialog, _ ->
                    approved = false
                    dialog.dismiss()
                    latch.countDown()
                }
                .setPositiveButton("发送") { dialog, _ ->
                    approved = true
                    dialog.dismiss()
                    latch.countDown()
                }
                .setOnCancelListener {
                    approved = false
                    latch.countDown()
                }
                .show()
        }
        if (!latch.await(60, TimeUnit.SECONDS)) {
            return false
        }
        return approved
    }

    private fun canShowConfirmationDialog(): Boolean {
        if (activity.isFinishing || activity.isDestroyed) return false
        return isActivityResumed()
    }

    // ── Expanded Android Native Actions (clipboard / apps / device) ──

    private fun readClipboard(): Map<String, Any?> {
        var text = ""
        val latch = CountDownLatch(1)
        activity.runOnUiThread {
            try {
                val cm = activity.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                val clip = cm?.primaryClip
                if (clip != null && clip.itemCount > 0) {
                    text = clip.getItemAt(0).coerceToText(activity)?.toString() ?: ""
                }
            } finally {
                latch.countDown()
            }
        }
        latch.await(3, TimeUnit.SECONDS)
        val bounded = if (text.length > 4000) text.take(4000) else text
        return mapOf(
            "ok" to true,
            "text" to bounded,
            "truncated" to (text.length > 4000),
        )
    }

    private fun writeClipboard(p: Map<String, Any?>): Map<String, Any?> {
        val text = (p["text"] as? String) ?: error("text required")
        val latch = CountDownLatch(1)
        activity.runOnUiThread {
            try {
                val cm = activity.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                cm?.setPrimaryClip(ClipData.newPlainText("ClawChat", text))
            } finally {
                latch.countDown()
            }
        }
        latch.await(3, TimeUnit.SECONDS)
        return mapOf("ok" to true, "length" to text.length)
    }

    private fun listInstalledApps(p: Map<String, Any?>): Map<String, Any?> {
        val query = (p["query"] as? String)?.trim()?.lowercase() ?: ""
        val limit = ((p["limit"] as? Number)?.toInt() ?: 40).coerceIn(1, 100)
        val pm = activity.packageManager
        val mainIntent = Intent(Intent.ACTION_MAIN, null).apply {
            addCategory(Intent.CATEGORY_LAUNCHER)
        }
        val resolved = pm.queryIntentActivities(mainIntent, 0)
        val seen = HashSet<String>()
        val apps = mutableListOf<Map<String, String>>()
        for (info in resolved) {
            val pkg = info.activityInfo?.packageName ?: continue
            if (!seen.add(pkg)) continue
            val label = info.loadLabel(pm)?.toString()?.trim() ?: pkg
            if (query.isNotEmpty() &&
                !label.lowercase().contains(query) &&
                !pkg.lowercase().contains(query)
            ) {
                continue
            }
            apps.add(mapOf("name" to label, "packageName" to pkg))
        }
        apps.sortBy { it["name"]?.lowercase() }
        val sliced = apps.take(limit)
        return mapOf(
            "ok" to true,
            "count" to sliced.size,
            "totalMatches" to apps.size,
            "apps" to sliced,
        )
    }

    private fun launchApp(p: Map<String, Any?>): Map<String, Any?> {
        val pm = activity.packageManager
        var pkg = (p["packageName"] as? String)?.trim()
        val appName = (p["appName"] as? String)?.trim()
        if (pkg.isNullOrEmpty() && !appName.isNullOrEmpty()) {
            val needle = appName.lowercase()
            val mainIntent = Intent(Intent.ACTION_MAIN, null).apply {
                addCategory(Intent.CATEGORY_LAUNCHER)
            }
            val resolved = pm.queryIntentActivities(mainIntent, 0)
            pkg = resolved.firstOrNull {
                it.loadLabel(pm)?.toString()?.trim()?.equals(needle, ignoreCase = true) == true
            }?.activityInfo?.packageName
                ?: resolved.firstOrNull {
                    it.loadLabel(pm)?.toString()?.lowercase()?.contains(needle) == true
                }?.activityInfo?.packageName
        }
        if (pkg.isNullOrEmpty()) {
            return mapOf(
                "ok" to false,
                "error" to "not_found",
                "message" to "App not found. Use phone_read listInstalledApps to find the exact packageName.",
            )
        }
        val launchIntent = pm.getLaunchIntentForPackage(pkg)
            ?: return mapOf(
                "ok" to false,
                "error" to "no_launcher",
                "message" to "Package $pkg has no launchable activity.",
            )
        launchIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        activity.startActivity(launchIntent)
        val arrival = ClawAccessibilityService.waitForPackageWindow(pkg)
        return mapOf("ok" to true, "packageName" to pkg) + arrival
    }

    private fun getDeviceInfo(): Map<String, Any?> {
        val bm = activity.getSystemService(Context.BATTERY_SERVICE) as? BatteryManager
        val batteryPct = bm?.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY) ?: -1
        val charging = bm?.isCharging ?: false

        val cm = activity.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        val netType = try {
            val caps = cm?.getNetworkCapabilities(cm.activeNetwork)
            when {
                caps == null -> "none"
                caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
                else -> "other"
            }
        } catch (_: Exception) {
            "unknown"
        }

        val now = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ssZ", Locale.US).format(Date())
        return mapOf(
            "ok" to true,
            "manufacturer" to Build.MANUFACTURER,
            "model" to Build.MODEL,
            "androidVersion" to Build.VERSION.RELEASE,
            "sdkInt" to Build.VERSION.SDK_INT,
            "batteryPercent" to batteryPct,
            "charging" to charging,
            "network" to netType,
            "timezone" to TimeZone.getDefault().id,
            "localTime" to now,
            "accessibilityEnabled" to ClawAccessibilityService.isRunning(),
        )
    }

    companion object {
        const val PERMISSION_REQUEST = 2001
    }

    private val permissionRequests = PermissionRequestGuard()
    private val mediaAndDeepLink by lazy { PhoneMediaAndDeepLinkHelper(activity) }
}
