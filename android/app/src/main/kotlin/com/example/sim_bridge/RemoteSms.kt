package com.example.sim_bridge

import android.Manifest
import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.telephony.SmsManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.concurrent.futures.CallbackToFutureAdapter
import androidx.work.*
import com.google.android.gms.tasks.Tasks
import com.google.common.util.concurrent.ListenableFuture
import com.google.firebase.messaging.FirebaseMessaging
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import org.json.JSONArray
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.util.UUID
import java.util.concurrent.Executor
import java.util.concurrent.TimeUnit

internal object RemoteSms {
    private fun prefs(context: Context) = context.getSharedPreferences("sim_bridge_outbox", Context.MODE_PRIVATE)
    fun permitted(context: Context) = context.checkSelfPermission(Manifest.permission.SEND_SMS) == PackageManager.PERMISSION_GRANTED
    fun enabled(context: Context) = prefs(context).getBoolean("enabled", false) && permitted(context) &&
        SmsForwarding.config(context) != null && ForwardingSim.selected(context) != null

    fun state(context: Context): Map<String, Any> {
        val generation = SmsForwarding.config(context)?.optString("generation").orEmpty()
        return mapOf("enabled" to enabled(context), "registered" to (enabled(context) &&
            prefs(context).getString("registered", "") == generation + ForwardingSim.revision(context) + ForwardingSim.senderSignature(context)))
    }

    fun setEnabled(context: Context, value: Boolean) {
        if (value) require(permitted(context) && SmsForwarding.config(context) != null && ForwardingSim.selected(context) != null)
        check(prefs(context).edit().putBoolean("enabled", value).remove("registered").commit())
        if (value) schedule(context) else WorkManager.getInstance(context).cancelUniqueWork("sim_bridge_outbox_periodic")
        kick(context)
    }

    fun schedule(context: Context) {
        if (!enabled(context)) return
        WorkManager.getInstance(context).enqueueUniquePeriodicWork("sim_bridge_outbox_periodic", ExistingPeriodicWorkPolicy.KEEP,
            PeriodicWorkRequestBuilder<RemoteSmsWorker>(15, TimeUnit.MINUTES)
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()).build())
    }

    fun kick(context: Context): Operation = WorkManager.getInstance(context).enqueueUniqueWork(
        "sim_bridge_outbox_now", ExistingWorkPolicy.APPEND_OR_REPLACE,
        OneTimeWorkRequestBuilder<RemoteSmsWorker>()
            .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
            .setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
            .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS).build())

    fun registered(context: Context, value: String) { prefs(context).edit().putString("registered", value).apply() }

    fun ids(context: Context): Set<String> = prefs(context).getStringSet("pending", emptySet()).orEmpty().toSet()
    @Synchronized fun entry(context: Context, id: String): JSONObject? = runCatching {
        prefs(context).getString("msg_$id", null)?.let { JSONObject(SmsForwarding.decrypt(it)) }
    }.getOrNull()
    @Synchronized fun save(context: Context, id: String, entry: JSONObject) {
        check(prefs(context).edit().putString("msg_$id", SmsForwarding.encrypt(entry.toString()))
            .putStringSet("pending", ids(context) + id).commit())
    }
    @Synchronized fun remove(context: Context, id: String) {
        check(prefs(context).edit().remove("msg_$id").putStringSet("pending", ids(context) - id).commit())
    }

    @Synchronized fun getOrCreate(context: Context, id: String): JSONObject {
        entry(context, id)?.let { return it }
        val created = JSONObject().put("claimId", UUID.randomUUID().toString())
            .put("state", "pending").put("dispatched", false)
        save(context, id, created)
        return created
    }

    @Synchronized fun beginDispatch(context: Context, id: String, claimId: String, parts: Int): Boolean {
        val current = entry(context, id) ?: return false
        if (current.optBoolean("dispatched") || current.optString("state") != "pending" || current.optString("claimId") != claimId) return false
        current.put("dispatched", true).put("dispatchAt", System.currentTimeMillis()).put("parts", parts)
        save(context, id, current)
        return true
    }

    @Synchronized fun removeUnsent(context: Context, id: String, claimId: String) {
        val current = entry(context, id) ?: return
        if (!current.optBoolean("dispatched") && current.optString("claimId") == claimId) remove(context, id)
    }

    @Synchronized fun failBeforeDispatch(context: Context, id: String, claimId: String) {
        val current = entry(context, id) ?: return
        if (current.optBoolean("dispatched") || current.optString("claimId") != claimId || current.optString("state") != "pending") return
        current.put("state", "failed").put("error", "The selected SIM or sending settings changed.")
        save(context, id, current)
    }

    @Synchronized fun onResult(context: Context, id: String, part: Int, result: Int) {
        val entry = entry(context, id) ?: return
        if (entry.optString("state") == "failed" || entry.optString("state") == "sent") return
        if (part < 0 || part >= entry.optInt("parts")) return
        if (result != Activity.RESULT_OK) {
            val error = when (result) {
                SmsManager.RESULT_ERROR_NO_SERVICE -> "No mobile signal. SMS was not sent."
                SmsManager.RESULT_ERROR_RADIO_OFF -> "The mobile radio is off. SMS was not sent."
                SmsManager.RESULT_ERROR_LIMIT_EXCEEDED -> "Android SMS sending limit reached."
                SmsManager.RESULT_ERROR_SHORT_CODE_NOT_ALLOWED, SmsManager.RESULT_ERROR_SHORT_CODE_NEVER_ALLOWED ->
                    "Android blocked this short code. Allow premium SMS for Sim Bridge in Android Settings before trying a new message."
                else -> "The mobile network could not send this SMS (code $result)."
            }
            entry.put("state", "failed").put("error", error)
        } else {
            val parts = entry.optJSONArray("sentParts") ?: JSONArray()
            if ((0 until parts.length()).none { parts.optInt(it) == part }) parts.put(part)
            entry.put("sentParts", parts)
            if (parts.length() == entry.getInt("parts")) entry.put("state", "sent").remove("error")
        }
        entry.put("acked", false)
        save(context, id, entry)
    }

    @Synchronized fun markUnknown(context: Context, id: String, onlyIfStale: Boolean) {
        val entry = entry(context, id) ?: return
        if (entry.optString("state") != "pending" || !entry.optBoolean("dispatched")) return
        if (onlyIfStale && entry.optLong("dispatchAt") >= System.currentTimeMillis() - 120000) return
        entry.put("state", "unknown").put("acked", false)
            .put("error", "Android has not confirmed the result. It will not be sent again automatically.")
        save(context, id, entry)
    }

    @Synchronized fun acknowledgeUnknown(context: Context, id: String) {
        val entry = entry(context, id) ?: return
        if (entry.optString("state") == "unknown") { entry.put("acked", true); save(context, id, entry) }
    }
}

class BridgeMessagingService : FirebaseMessagingService() {
    override fun onNewToken(token: String) { if (RemoteSms.enabled(this)) RemoteSms.kick(this) }
    override fun onMessageReceived(message: RemoteMessage) {
        if (message.data["kind"] == "outbox" && RemoteSms.enabled(this)) {
            Log.i("SimBridgeOutbox", "Android SMS wake-up received")
            RemoteSms.kick(this)
        }
    }
}

class SmsSendResultReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val id = intent.getStringExtra("id") ?: return
        if (!id.matches(Regex("[0-9a-f-]{36}"))) return
        RemoteSms.onResult(context, id, intent.getIntExtra("part", -1), resultCode)
        val pending = goAsync()
        runCatching {
            RemoteSms.kick(context).result.addListener({ pending.finish() }, Executor { it.run() })
        }.onFailure { pending.finish() }
    }
}

class RemoteSmsWorker(context: Context, parameters: WorkerParameters) : Worker(context, parameters) {
    override fun getForegroundInfoAsync(): ListenableFuture<ForegroundInfo> {
        val manager = applicationContext.getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(NotificationChannel("bridge_outbox", "SMS sending", NotificationManager.IMPORTANCE_LOW))
        val notification = NotificationCompat.Builder(applicationContext, "bridge_outbox")
            .setSmallIcon(android.R.drawable.stat_notify_sync).setContentTitle("Sim Bridge")
            .setContentText("Checking SMS requested from your iPhone").setSilent(true).build()
        return CallbackToFutureAdapter.getFuture { completer ->
            completer.set(ForegroundInfo(7303, notification)); "sim_bridge_outbox"
        }
    }

    private fun post(config: JSONObject, action: String, extra: JSONObject = JSONObject()): JSONObject {
        extra.put("action", action).put("generation", config.getString("generation"))
            .put("simRevision", ForwardingSim.revision(applicationContext))
        val connection = URL(config.getString("endpoint")).openConnection() as HttpURLConnection
        try {
            connection.requestMethod = "POST"; connection.instanceFollowRedirects = false
            connection.connectTimeout = 10000; connection.readTimeout = 20000; connection.doOutput = true
            connection.setRequestProperty("Content-Type", "application/json")
            connection.setRequestProperty("Authorization", "Bearer " + config.getString("token"))
            connection.outputStream.use { it.write(extra.toString().toByteArray(Charsets.UTF_8)) }
            if (connection.responseCode !in 200..299) throw java.io.IOException("Outbox HTTP ${connection.responseCode}")
            return connection.inputStream.bufferedReader().use { JSONObject(it.readText()) }
        } finally { connection.disconnect() }
    }

    private fun flushResults(config: JSONObject) {
        for (id in RemoteSms.ids(applicationContext)) {
            RemoteSms.markUnknown(applicationContext, id, true)
            val entry = RemoteSms.entry(applicationContext, id) ?: continue
            val state = entry.optString("state")
            if (state in listOf("sent", "failed", "unknown") && !entry.optBoolean("acked")) {
                post(config, "outgoingResult", JSONObject().put("id", id).put("claimId", entry.getString("claimId"))
                    .put("status", state).put("error", entry.optString("error").takeIf { it.isNotEmpty() } ?: JSONObject.NULL))
                if (state == "unknown") RemoteSms.acknowledgeUnknown(applicationContext, id)
                else RemoteSms.remove(applicationContext, id)
            } else if (state == "unknown" && entry.optLong("dispatchAt") < System.currentTimeMillis() - 86400000) {
                RemoteSms.remove(applicationContext, id)
            }
        }
    }

    @Suppress("DEPRECATION")
    override fun doWork(): Result {
        val config = SmsForwarding.config(applicationContext) ?: return Result.success()
        return try {
            flushResults(config)
            if (!RemoteSms.enabled(applicationContext)) {
                post(config, "pauseSender"); return Result.success()
            }
            val sub = ForwardingSim.selected(applicationContext) ?: return Result.success()
            val revision = ForwardingSim.revision(applicationContext)
            val token = Tasks.await(FirebaseMessaging.getInstance().token, 25, TimeUnit.SECONDS)
            post(config, "registerSender", JSONObject().put("fcmToken", token).put("subscriptionId", sub)
                .put("sims", JSONArray(ForwardingSim.senderSims(applicationContext))))
            RemoteSms.registered(applicationContext, config.getString("generation") + revision + ForwardingSim.senderSignature(applicationContext))
            Log.i("SimBridgeOutbox", "Android sender registered")
            val commands = post(config, "pollOutbox").getJSONArray("commands")
            for (i in 0 until commands.length()) {
                if (isStopped) return Result.retry()
                val id = commands.getJSONObject(i).getString("id")
                val entry = RemoteSms.getOrCreate(applicationContext, id)
                if (entry.optBoolean("dispatched")) continue
                val claimed = post(config, "claimOutgoing", JSONObject().put("id", id).put("claimId", entry.getString("claimId")))
                if (!claimed.optBoolean("claimed")) { RemoteSms.removeUnsent(applicationContext, id, entry.getString("claimId")); continue }
                val command = claimed.getJSONObject("command")
                if (!RemoteSms.enabled(applicationContext) || ForwardingSim.selected(applicationContext) != sub ||
                    ForwardingSim.revision(applicationContext) != revision ||
                    SmsForwarding.config(applicationContext)?.optString("generation") != config.getString("generation") ||
                    command.optString("sender_sim_revision") != revision || command.optString("sender_generation") != config.getString("generation")) {
                    RemoteSms.failBeforeDispatch(applicationContext, id, entry.getString("claimId")); continue
                }
                val active = ForwardingSim.subscriptions(applicationContext).associate {
                    it.subscriptionId to ForwardingSim.senderKey(applicationContext, it.subscriptionId)
                }
                val sendingSub = resolveSendingSubscription(
                    if (command.has("sender_subscription_id")) command.optInt("sender_subscription_id") else null,
                    command.optString("sender_sim_key").takeIf { it.isNotBlank() && it != "null" }, sub, active,
                )
                if (sendingSub == null) {
                    RemoteSms.failBeforeDispatch(applicationContext, id, entry.getString("claimId")); continue
                }
                val number = command.getString("sender")
                require(isSmsRecipient(number))
                val message = command.getString("message")
                require(message.isNotBlank() && message.length <= 1600)
                val manager = SmsManager.getSmsManagerForSubscriptionId(sendingSub)
                val parts = manager.divideMessage(message)
                val callbacks = ArrayList<PendingIntent>()
                for (part in parts.indices) {
                    val intent = Intent(applicationContext, SmsSendResultReceiver::class.java)
                        .setData(Uri.parse("simbridge://sms-result/$id/$part")).putExtra("id", id).putExtra("part", part)
                    callbacks.add(PendingIntent.getBroadcast(applicationContext, 0, intent,
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
                }
                // Persist BEFORE calling the modem. An interrupted attempt is never
                // automatically sent a second time, even if its result is unknown.
                if (isStopped) return Result.retry()
                if (!RemoteSms.beginDispatch(applicationContext, id, entry.getString("claimId"), parts.size)) continue
                try {
                    if (parts.size == 1) manager.sendTextMessage(number, null, message, callbacks[0], null)
                    else manager.sendMultipartTextMessage(number, null, parts, callbacks, null)
                } catch (_: Exception) {
                    RemoteSms.markUnknown(applicationContext, id, false)
                }
            }
            flushResults(config)
            Result.success()
        } catch (_: Exception) { Result.retry() }
    }
}

internal fun isSmsRecipient(number: String): Boolean =
    number.matches(Regex("(?:[0-9]{3,6}|\\+?[0-9]{7,15})"))

internal fun resolveSendingSubscription(id: Int?, key: String?, defaultId: Int, active: Map<Int, String>): Int? {
    val chosen = id ?: defaultId
    val actualKey = active[chosen] ?: return null
    return chosen.takeIf { key == null || key == actualKey }
}
