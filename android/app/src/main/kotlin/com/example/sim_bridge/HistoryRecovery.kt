package com.example.sim_bridge

import android.Manifest
import android.content.Context
import android.content.ComponentName
import android.content.pm.PackageManager
import android.provider.CallLog.Calls
import android.provider.Telephony
import android.telecom.PhoneAccountHandle
import android.telecom.TelecomManager
import androidx.work.*
import java.util.Calendar
import java.util.UUID
import java.util.concurrent.TimeUnit
import org.json.JSONObject

internal object HistoryRecovery {
    fun accountKey(component: String, id: String): String =
        UUID.nameUUIDFromBytes(((ComponentName.unflattenFromString(component)?.flattenToString()
            ?: component) + "|" + id).toByteArray()).toString()

    private fun preferences(context: Context) =
        context.getSharedPreferences("sim_bridge_selected_sim", Context.MODE_PRIVATE)

    fun accounts(context: Context): List<Pair<String, String>> = try {
        val telecom = context.getSystemService(TelecomManager::class.java)
        telecom.callCapablePhoneAccounts.map { handle ->
            accountKey(handle.componentName.flattenToString(), handle.id) to
                telecom.getPhoneAccount(handle)?.label.toString()
        }
    } catch (_: SecurityException) { emptyList() }

    fun selectedAccount(context: Context): String? {
        val sub = ForwardingSim.selected(context) ?: return null
        val entries = accounts(context)
        val saved = preferences(context).getString("account_$sub", null)
        if (saved != null) return saved.takeIf { key -> entries.any { it.first == key } }
        val info = ForwardingSim.subscriptions(context).singleOrNull { it.subscriptionId == sub } ?: return null
        val names = setOf(info.displayName.toString().trim().lowercase(), info.carrierName.toString().trim().lowercase())
        return entries.singleOrNull { it.second.trim().lowercase() in names }?.first
    }

    fun selectAccount(context: Context, key: String): Boolean {
        val sub = ForwardingSim.selected(context) ?: return false
        if (accounts(context).none { it.first == key }) return false
        return preferences(context).edit().putString("account_$sub", key).commit()
    }

    fun callId(sub: Int, date: Long, number: String): String =
        UUID.nameUUIDFromBytes("call|$sub|$date|$number".toByteArray()).toString()

    fun smsId(sub: Int, date: Long, sender: String, body: String): String =
        UUID.nameUUIDFromBytes("sms|$sub|$date|$sender|$body".toByteArray()).toString()

    fun schedule(context: Context) {
        val request = PeriodicWorkRequestBuilder<HistoryRecoveryWorker>(15, TimeUnit.MINUTES)
            .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
            .build()
        WorkManager.getInstance(context).enqueueUniquePeriodicWork(
            "sim_bridge_history", ExistingPeriodicWorkPolicy.KEEP, request,
        )
    }

    fun kick(context: Context) {
        if (SmsForwarding.config(context) == null) return
        val request = OneTimeWorkRequestBuilder<HistoryRecoveryWorker>()
            .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
            .setInitialDelay(3, TimeUnit.SECONDS).build()
        WorkManager.getInstance(context).enqueueUniqueWork(
            "sim_bridge_inbox_check", ExistingWorkPolicy.KEEP, request,
        )
    }

    fun recover(context: Context): Pair<Int, Int> {
        val config = SmsForwarding.config(context) ?: error("Enable forwarding first.")
        val sub = ForwardingSim.selected(context) ?: error("Choose the forwarding SIM first.")
        val since = Calendar.getInstance().apply {
            add(Calendar.DAY_OF_YEAR, -1)
            set(Calendar.HOUR_OF_DAY, 0); set(Calendar.MINUTE, 0)
            set(Calendar.SECOND, 0); set(Calendar.MILLISECOND, 0)
        }.timeInMillis
        var smsCount = 0
        var callCount = 0
        val checkpoint = context.getSharedPreferences("sim_bridge_history", Context.MODE_PRIVATE)
        val checkpointKey = config.getString("generation") + ForwardingSim.revision(context)
        val queuedIds = checkpoint.getStringSet(checkpointKey, emptySet()).orEmpty().toMutableSet()
        fun queue(event: JSONObject): Boolean {
            val id = event.getString("id")
            if (id in queuedIds) return false
            event.put("simRevision", ForwardingSim.revision(context))
            val request = OneTimeWorkRequestBuilder<SmsUploadWorker>()
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                .setInputData(workDataOf(
                    "event" to SmsForwarding.encrypt(event.toString()),
                    "generation" to config.getString("generation"),
                    "call" to (event.getString("action") == "call"),
                )).addTag(if (event.getString("action") == "call") SmsForwarding.callWorkTag else SmsForwarding.workTag)
                .build()
            WorkManager.getInstance(context).enqueueUniqueWork(
                "history_" + event.getString("id"), ExistingWorkPolicy.KEEP, request,
            ).result.get()
            queuedIds.add(id)
            checkpoint.edit().clear().putStringSet(checkpointKey, queuedIds.takeLastIds()).commit()
            return true
        }
        if (SmsForwarding.enabled(config, "sms") &&
            context.checkSelfPermission(Manifest.permission.READ_SMS) == PackageManager.PERMISSION_GRANTED) {
            context.contentResolver.query(
                Telephony.Sms.Inbox.CONTENT_URI,
                arrayOf("_id", "address", "body", "date", "sub_id", "date_sent"),
                "date >= ?", arrayOf(since.toString()), "date ASC",
            )?.use { cursor ->
                while (cursor.moveToNext()) {
                    val receivingSub = cursor.getInt(4)
                    if (!ForwardingSim.acceptsSms(context, receivingSub)) continue
                    val original = cursor.getString(2).orEmpty()
                    val content = shareableSmsBody(original)
                    // The broadcast uses the PDU sender timestamp. Inbox "date"
                    // is arrival time and otherwise gives the same SMS a second ID.
                    val sentAt = cursor.getLong(5).takeIf { it > 0 } ?: cursor.getLong(3)
                    val id = smsId(receivingSub, sentAt, cursor.getString(1).orEmpty(), original)
                    if (queue(JSONObject().put("action", "sms").put("id", id)
                        .put("smsSubscription", receivingSub)
                        .put("receivedAt", cursor.getLong(3))
                        .put("sender", if (content != null) cursor.getString(1)?.take(64) else JSONObject.NULL)
                        .put("message", content ?: JSONObject.NULL))) smsCount++
                }
            }
        }
        val selectedAccount = selectedAccount(context)
        if (SmsForwarding.enabled(config, "calls") && hasCallPermissions(context) && selectedAccount != null) {
            context.contentResolver.query(
                Calls.CONTENT_URI,
                arrayOf(Calls.DATE, Calls.NUMBER, Calls.TYPE, Calls.DURATION, Calls.PHONE_ACCOUNT_ID, Calls.PHONE_ACCOUNT_COMPONENT_NAME),
                "${Calls.DATE} >= ? AND ${Calls.TYPE} IN (?, ?, ?)",
                arrayOf(since.toString(), Calls.INCOMING_TYPE.toString(), Calls.MISSED_TYPE.toString(), Calls.REJECTED_TYPE.toString()),
                "${Calls.DATE} ASC",
            )?.use { cursor ->
                while (cursor.moveToNext()) {
                    if (accountKey(cursor.getString(5).orEmpty(), cursor.getString(4).orEmpty()) != selectedAccount) continue
                    val number = cursor.getString(1).orEmpty()
                    val date = cursor.getLong(0)
                    val mappings = SmsForwarding.callMappings(context)
                    val match = (0 until mappings.length()).map { mappings.getJSONObject(it) }
                        .filter {
                            it.optString("simRevision") == ForwardingSim.revision(context) &&
                            kotlin.math.abs(it.optLong("receivedAt") - date) < 15000 &&
                            android.telephony.PhoneNumberUtils.compare(it.optString("number"), number)
                        }.minByOrNull { kotlin.math.abs(it.optLong("receivedAt") - date) }
                    val id = match?.getString("id") ?: callId(sub, date, number)
                    val status = when (cursor.getInt(2)) {
                        Calls.MISSED_TYPE -> "missed"
                        Calls.REJECTED_TYPE -> "declined"
                        else -> "answered"
                    }
                    if (queue(JSONObject().put("action", "call").put("id", id).put("receivedAt", date)
                        .put("number", number.take(64).takeIf(String::isNotBlank) ?: JSONObject.NULL)
                        .put("status", status).put("durationSeconds", cursor.getInt(3).coerceAtLeast(0)))) callCount++
                }
            }
        }
        return smsCount to callCount
    }
}

private fun Set<String>.takeLastIds(): Set<String> = toList().takeLast(5000).toSet()

class HistoryRecoveryWorker(context: Context, parameters: WorkerParameters) : Worker(context, parameters) {
    override fun doWork(): Result {
        if (SmsForwarding.config(applicationContext) == null) return Result.success()
        return try {
            HistoryRecovery.recover(applicationContext)
            retryPendingNotifications(applicationContext)
            Result.success()
        } catch (_: RuntimeException) { Result.retry() }
    }
}

private fun retryPendingNotifications(context: Context) {
    val config = SmsForwarding.config(context) ?: return
    val connection = java.net.URL(config.getString("endpoint")).openConnection() as java.net.HttpURLConnection
    try {
        connection.requestMethod = "POST"
        connection.connectTimeout = 10000
        connection.readTimeout = 35000
        connection.doOutput = true
        connection.setRequestProperty("Content-Type", "application/json")
        connection.setRequestProperty("Authorization", "Bearer " + config.getString("token"))
        connection.outputStream.use { it.write("{\"action\":\"retryNotifications\"}".toByteArray()) }
        check(connection.responseCode in 200..299) { "Notification recovery pending" }
        connection.inputStream.close()
    } catch (_: java.io.IOException) {
        throw IllegalStateException("Notification recovery pending")
    } finally { connection.disconnect() }
}

class BridgeBootReceiver : android.content.BroadcastReceiver() {
    override fun onReceive(context: Context, intent: android.content.Intent) {
        if (intent.action != android.content.Intent.ACTION_BOOT_COMPLETED) return
        runCatching {
            CallMonitorService.update(context); HistoryRecovery.schedule(context)
            if (RemoteSms.enabled(context)) { RemoteSms.schedule(context); RemoteSms.kick(context) }
        }
    }
}
