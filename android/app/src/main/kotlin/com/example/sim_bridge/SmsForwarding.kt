package com.example.sim_bridge

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.ContactsContract.PhoneLookup
import android.provider.Telephony
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.util.Log
import androidx.work.Constraints
import androidx.work.ExistingWorkPolicy
import androidx.work.BackoffPolicy
import androidx.work.ForegroundInfo
import androidx.work.OutOfQuotaPolicy
import androidx.core.app.NotificationCompat
import androidx.concurrent.futures.CallbackToFutureAdapter
import com.google.common.util.concurrent.ListenableFuture
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.KeyStore
import java.util.UUID
import java.util.concurrent.Executor
import java.util.concurrent.TimeUnit
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.json.JSONObject

internal fun hasSmsPermission(context: Context): Boolean =
    context.checkSelfPermission(Manifest.permission.RECEIVE_SMS) == PackageManager.PERMISSION_GRANTED

internal fun hasContactsPermission(context: Context): Boolean =
    context.checkSelfPermission(Manifest.permission.READ_CONTACTS) == PackageManager.PERMISSION_GRANTED

internal object SmsForwarding {
    const val workTag = "sim_bridge_sms"
    const val callWorkTag = "sim_bridge_calls"
    private const val keyAlias = "sim_bridge_sms"
    private const val ivSize = 12

    private fun settings(context: Context) =
        context.getSharedPreferences("sim_bridge_sms", Context.MODE_PRIVATE)

    fun enable(context: Context, endpoint: String, token: String, feature: String): Boolean {
        val url = URL(endpoint)
        require(url.protocol == "https" && url.host.isNotBlank() && url.userInfo == null)
        val config = JSONObject()
            .put("endpoint", endpoint)
            .put("token", token)
            .put("generation", UUID.randomUUID().toString())
            .put("sms", feature == "sms")
            .put("calls", feature == "calls")
        return save(context, config)
    }

    fun disable(context: Context): Boolean {
        if (!settings(context).edit().remove("config").remove("active_call").remove("supabase_backup").commit()) return false
        RemoteSms.setEnabled(context, false)
        val work = WorkManager.getInstance(context)
        work.cancelAllWorkByTag(workTag)
        work.cancelAllWorkByTag(callWorkTag)
        return true
    }

    fun enabled(config: JSONObject, feature: String): Boolean =
        config.optBoolean(feature, feature == "sms")

    fun setEnabled(context: Context, feature: String, value: Boolean): Boolean {
        val config = config(context) ?: return !value
        config.put(feature, value)
        if (!value && !enabled(config, "sms") && !enabled(config, "calls") && !RemoteSms.enabled(context)) return disable(context)
        if (!save(context, config)) return false
        if (!value) {
            if (feature == "calls") clearActiveCall(context)
            WorkManager.getInstance(context).cancelAllWorkByTag(if (feature == "calls") callWorkTag else workTag)
        }
        return true
    }

    private fun save(context: Context, config: JSONObject): Boolean =
        settings(context).edit().putString("config", encrypt(config.toString())).commit()

    fun activeCall(context: Context): JSONObject? {
        val value = settings(context).getString("active_call", null) ?: return null
        return runCatching { JSONObject(decrypt(value)) }.getOrNull()
    }

    @Synchronized
    fun saveActiveCall(context: Context, event: JSONObject): Boolean {
        val entries = callMappings(context)
        entries.put(JSONObject(event.toString()))
        while (entries.length() > 500) entries.remove(0)
        return settings(context).edit().putString("active_call", encrypt(event.toString()))
            .putString("call_mappings", encrypt(entries.toString())).commit()
    }

    fun callMappings(context: Context): org.json.JSONArray =
        runCatching {
            settings(context).getString("call_mappings", null)?.let {
                org.json.JSONArray(decrypt(it))
            } ?: org.json.JSONArray()
        }.getOrDefault(org.json.JSONArray())

    fun clearActiveCall(context: Context) {
        settings(context).edit().remove("active_call").commit()
    }

    fun config(context: Context): JSONObject? {
        val encrypted = settings(context).getString("config", null) ?: return null
        return runCatching { JSONObject(decrypt(encrypted)) }.getOrNull()
    }

    @Synchronized
    fun finalizeFirebase(context: Context): Boolean {
        val current = config(context)
        if (current != null && URL(current.getString("endpoint")).path != "/api/firebase-bridge") {
            check(disable(context)) { "Could not clear retired forwarding configuration." }
            return false
        }
        check(settings(context).edit().remove("supabase_backup").commit()) {
            "Could not clear retired credentials."
        }
        return true
    }

    @Synchronized
    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(keyAlias, null) as? SecretKey)?.let { return it }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        generator.init(
            KeyGenParameterSpec.Builder(
                keyAlias,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build(),
        )
        return generator.generateKey()
    }

    fun encrypt(value: String): String {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key())
        return Base64.encodeToString(cipher.iv + cipher.doFinal(value.toByteArray()), Base64.NO_WRAP)
    }

    fun decrypt(value: String): String {
        val bytes = Base64.decode(value, Base64.NO_WRAP)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, bytes, 0, ivSize))
        return cipher.doFinal(bytes, ivSize, bytes.size - ivSize).decodeToString()
    }
}

class IncomingSmsReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Telephony.Sms.Intents.SMS_RECEIVED_ACTION || !hasSmsPermission(context)) return
        val config = SmsForwarding.config(context) ?: return
        if (!SmsForwarding.enabled(config, "sms")) return
        val sub = ForwardingSim.smsSubscription(context, intent)
        if (sub == null) {
            // OEM broadcasts can omit SIM metadata. The inbox records the real
            // receiving subscription shortly afterwards; use that rather than guessing.
            HistoryRecovery.kick(context)
            return
        }
        if (!ForwardingSim.acceptsSms(context, sub)) return
        val parts = Telephony.Sms.Intents.getMessagesFromIntent(intent) ?: return
        val first = parts.firstOrNull() ?: return
        val sender = first.displayOriginatingAddress?.take(64)
        val body = parts.joinToString("") { it?.displayMessageBody.orEmpty() }
        val content = shareableSmsBody(body)
        val event = JSONObject()
            .put("action", "sms")
            .put("id", HistoryRecovery.smsId(sub, first.timestampMillis, sender.orEmpty(), body))
            .put("smsSubscription", sub)
            .put("receivedAt", first.timestampMillis.takeIf { it > 0 } ?: System.currentTimeMillis())
            .put("sender", if (content != null) sender else JSONObject.NULL)
            .put("message", content ?: JSONObject.NULL)
            .put("simRevision", ForwardingSim.revision(context))

        enqueueForwarding(context, event, config, goAsync())
    }
}

internal fun enqueueForwarding(
    context: Context,
    event: JSONObject,
    config: JSONObject,
    pending: BroadcastReceiver.PendingResult? = null,
    resolveCall: Boolean = false,
) {
    try {
        val call = event.getString("action") == "call"
        val request = OneTimeWorkRequestBuilder<SmsUploadWorker>()
            .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
            .setInitialDelay(if (resolveCall) 2L else 0L, TimeUnit.SECONDS)
            .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
            .setInputData(
                workDataOf(
                    "event" to SmsForwarding.encrypt(event.toString()),
                    "generation" to config.getString("generation"),
                    "resolve_call" to resolveCall,
                    "call" to call,
                ),
            )
            .addTag(if (call) SmsForwarding.callWorkTag else SmsForwarding.workTag)
            .apply {
                if (!resolveCall) setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
            }
            .build()
        val manager = WorkManager.getInstance(context)
        val operation = if (call) {
            manager.enqueueUniqueWork(
                "sim_bridge_call_" + event.getString("id"),
                if (resolveCall) ExistingWorkPolicy.APPEND_OR_REPLACE else ExistingWorkPolicy.KEEP,
                request,
            ).result
        } else {
            manager.enqueue(request).result
        }
        operation.addListener({
            try {
                operation.get()
            } catch (_: Exception) {
                Log.w("SimBridge", "Could not queue an alert")
            } finally {
                pending?.finish()
            }
        }, Executor { it.run() })
    } catch (_: Exception) {
        Log.w("SimBridge", "Could not prepare an alert for sync")
        pending?.finish()
    }
}

class SmsUploadWorker(context: Context, parameters: WorkerParameters) : Worker(context, parameters) {
    override fun getForegroundInfoAsync(): ListenableFuture<ForegroundInfo> {
        val manager = applicationContext.getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(NotificationChannel(
            "bridge_sync", "Message and call sync", NotificationManager.IMPORTANCE_LOW,
        ))
        val notification = NotificationCompat.Builder(applicationContext, "bridge_sync")
            .setSmallIcon(android.R.drawable.stat_notify_sync)
            .setContentTitle("Sim Bridge")
            .setContentText("Syncing an alert")
            .setSilent(true)
            .setOngoing(true)
            .build()
        return CallbackToFutureAdapter.getFuture { completer ->
            completer.set(ForegroundInfo(7301, notification))
            "sim_bridge_foreground"
        }
    }

    override fun doWork(): Result {
        val call = inputData.getBoolean("call", false)
        if (call && !hasCallPermissions(applicationContext) ||
            !call && !hasSmsPermission(applicationContext)) return Result.success()
        val config = SmsForwarding.config(applicationContext) ?: return Result.success()
        if (config.getString("generation") != inputData.getString("generation")) return Result.success()
        if (!SmsForwarding.enabled(config, if (call) "calls" else "sms")) return Result.success()
        val encrypted = inputData.getString("event") ?: return Result.failure()
        val event = runCatching { JSONObject(SmsForwarding.decrypt(encrypted)) }.getOrNull()
            ?: return Result.failure()
        if (ForwardingSim.selected(applicationContext) == null ||
            event.optString("simRevision") != ForwardingSim.revision(applicationContext) ||
            event.optString("simRevision").isEmpty()) return Result.success()
        if (!call && !ForwardingSim.acceptsSms(applicationContext,
                event.optInt("smsSubscription", ForwardingSim.selected(applicationContext) ?: -1))) return Result.success()
        if (!call && event.has("smsSubscription")) {
            val sourceSub = event.getInt("smsSubscription")
            event.put("subscriptionId", sourceSub)
            ForwardingSim.senderSims(applicationContext).firstOrNull { it["id"] == sourceSub }?.let {
                event.put("simLabel", it["label"])
            }
        }
        event.remove("smsSubscription")
        event.remove("simRevision")
        event.remove("generation")
        if (call && inputData.getBoolean("resolve_call", false)) {
            val record = findCompletedCall(applicationContext, event)
            if (record == null && runAttemptCount < 2) return Result.retry()
            event.put("status", record?.status ?: "ended")
            record?.durationSeconds?.let { event.put("durationSeconds", it) }
        }
        val numberKey = if (call) "number" else "sender"
        if ((call || !event.isNull("message")) && !event.isNull(numberKey) && hasContactsPermission(applicationContext)) {
            findContactName(applicationContext, event.getString(numberKey))?.let {
                event.put("contactName", it)
            }
        }

        return try {
            val connection = URL(config.getString("endpoint")).openConnection() as HttpURLConnection
            try {
                connection.requestMethod = "POST"
                connection.instanceFollowRedirects = false
                connection.connectTimeout = 10000
                connection.readTimeout = 35000
                connection.doOutput = true
                connection.setRequestProperty("Content-Type", "application/json")
                connection.setRequestProperty("Authorization", "Bearer " + config.getString("token"))
                if (isStopped) return Result.retry()
                connection.outputStream.use { it.write(event.toString().toByteArray()) }
                val code = connection.responseCode
                val status = applicationContext.getSharedPreferences("sim_bridge_sync", Context.MODE_PRIVATE)
                status.edit().putInt("http_status", code).apply()
                when (code) {
                    in 200..299 -> {
                        val response = connection.inputStream.bufferedReader().use { JSONObject(it.readText()) }
                        if (response.optBoolean("stored") &&
                            response.has("notified") && !response.optBoolean("notified") &&
                            (!call || event.optString("status") != "ringing")) return Result.retry()
                        status.edit().putLong("last_sync", System.currentTimeMillis()).apply()
                        Result.success()
                    }
                    401, 403, 408, 409, 429, in 500..599 -> Result.retry()
                    else -> Result.failure()
                }
            } finally {
                connection.disconnect()
            }
        } catch (_: IOException) {
            Result.retry()
        }
    }
}

private fun findContactName(context: Context, sender: String): String? = try {
    if (phoneSender.matches(sender)) {
        val uri = Uri.withAppendedPath(PhoneLookup.CONTENT_FILTER_URI, Uri.encode(sender))
        context.contentResolver.query(uri, arrayOf(PhoneLookup.DISPLAY_NAME), null, null, null)
            ?.use { cursor -> if (cursor.moveToFirst()) cursor.getString(0)?.trim()?.take(120) else null }
            ?.takeIf(String::isNotBlank)
    } else {
        null
    }
} catch (_: RuntimeException) {
    null
}

private val phoneSender = Regex("""[+0-9() .\-]{8,}""")

// Preserve carrier IDs, shortcodes, promotions and numeric details in ordinary SMS.
private val credentialText = Regex(
    """\b(?:otp|otc|(?:one[- ]time|verification|authentication|security|login|sign[- ]in|access|reset|temporary)[\s-]+(?:\w+\s+)?(?:code|pin|token|password|phrase)|(?:sign[- ]in|log[- ]?in|magic)\s+link|passwords?|passcodes?|passkeys?|(?:your|enter|temporary)\s+code|(?:your|enter|change|temporary)\s+(?:\w+\s+)?pin|(?:seed|recovery)\s+phrase|(?:do not|never)\s+share\s+(?:this|your|the)?\s*(?:code|pin|otp|password)|credentials?)\b|تصدیقی\s*کوڈ|پاس\s*ورڈ""",
    RegexOption.IGNORE_CASE,
)
private val standaloneCode = Regex(
    """\s*[<\[(]?(?:\p{Nd}{4,8}|\p{Nd}{2,4}[ -]\p{Nd}{2,4}|(?=[A-Z0-9]{5,12}\b)(?=[A-Z0-9]*[A-Z])(?=[A-Z0-9]*[0-9])[A-Z0-9]+)[>\])]?[.!]?\s*""",
)
private val codeInstruction = Regex(
    """\b(?:(?:use|enter|type|submit)\s+[\p{L}\p{Nd}-]*\p{Nd}[\p{L}\p{Nd}-]*\s+to\s+(?:continue|verify|confirm|authenticate|log\s*in|sign\s*in|authori[sz]e)|(?:pin\s*(?:is\s*)?[:=-]?\s*|(?:log\s*in|sign\s*in|verify)\s+(?:using|with)\s+)\p{Nd}{3,12})\b""",
    RegexOption.IGNORE_CASE,
)

internal fun shareableSmsBody(body: String): String? = body.takeIf {
    it.isNotBlank() && it.length <= 1600 &&
        !credentialText.containsMatchIn(it) && !standaloneCode.matches(it) &&
        !codeInstruction.containsMatchIn(it)
}
