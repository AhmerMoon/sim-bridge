package com.example.sim_bridge

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.provider.CallLog.Calls
import android.telephony.PhoneNumberUtils
import android.telephony.TelephonyManager
import java.util.UUID
import kotlin.math.abs
import org.json.JSONObject

internal val callPermissions = arrayOf(
    Manifest.permission.READ_PHONE_STATE,
    Manifest.permission.READ_CALL_LOG,
)

internal fun hasCallPermissions(context: Context): Boolean =
    callPermissions.all { context.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }

@Suppress("DEPRECATION")
class IncomingCallReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != TelephonyManager.ACTION_PHONE_STATE_CHANGED || !hasCallPermissions(context)) return
        val config = SmsForwarding.config(context) ?: return
        if (!SmsForwarding.enabled(config, "calls")) return
        if (!ForwardingSim.matches(context, intent)) return

        val active = SmsForwarding.activeCall(context)
            ?.takeIf { it.optString("generation") == config.optString("generation") }

        when (intent.getStringExtra(TelephonyManager.EXTRA_STATE)) {
            TelephonyManager.EXTRA_STATE_RINGING -> {
                // Android sends a duplicate broadcast without the number field.
                if (!intent.hasExtra(TelephonyManager.EXTRA_INCOMING_NUMBER)) return
                val now = System.currentTimeMillis()
                if (active != null && now - active.optLong("receivedAt") in 0..3_600_000) return
                val number = intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER)
                    ?.trim()?.take(64)?.takeIf(String::isNotEmpty)
                val event = JSONObject()
                    .put("action", "call")
                    .put("id", UUID.randomUUID().toString())
                    .put("status", "ringing")
                    .put("receivedAt", now)
                    .put("number", number ?: JSONObject.NULL)
                    .put("generation", config.getString("generation"))
                    .put("simRevision", ForwardingSim.revision(context))
                if (SmsForwarding.saveActiveCall(context, event)) {
                    enqueueForwarding(context, event, config, goAsync())
                }
            }

            TelephonyManager.EXTRA_STATE_IDLE -> {
                if (active == null) return
                SmsForwarding.clearActiveCall(context)
                enqueueForwarding(context, active, config, goAsync(), resolveCall = true)
            }
        }
    }
}

internal data class CompletedCall(val status: String, val durationSeconds: Int?)

@Suppress("DEPRECATION")
internal fun findCompletedCall(context: Context, event: JSONObject): CompletedCall? {
    val start = event.getLong("receivedAt")
    val expectedNumber = event.optString("number").takeUnless { event.isNull("number") }
    val types = arrayOf(Calls.INCOMING_TYPE, Calls.MISSED_TYPE, Calls.REJECTED_TYPE)
    val selection = "${Calls.DATE} BETWEEN ? AND ? AND ${Calls.TYPE} IN (?, ?, ?)"
    val args = arrayOf((start - 15_000).toString(), (start + 15_000).toString()) +
        types.map(Int::toString)
    return try {
        context.contentResolver.query(
            Calls.CONTENT_URI,
            arrayOf(Calls.DATE, Calls.NUMBER, Calls.TYPE, Calls.DURATION, Calls.NUMBER_PRESENTATION, Calls.PHONE_ACCOUNT_ID, Calls.PHONE_ACCOUNT_COMPONENT_NAME),
            selection,
            args,
            "${Calls.DATE} DESC",
        )?.use { cursor ->
            var nearest: CompletedCall? = null
            var distance = Long.MAX_VALUE
            while (cursor.moveToNext()) {
                val account = HistoryRecovery.selectedAccount(context) ?: continue
                if (HistoryRecovery.accountKey(cursor.getString(6).orEmpty(), cursor.getString(5).orEmpty()) != account) continue
                val number = cursor.getString(1)
                val matches = if (expectedNumber == null) {
                    number.isNullOrBlank() || cursor.getInt(4) != Calls.PRESENTATION_ALLOWED
                } else {
                    !number.isNullOrBlank() && PhoneNumberUtils.compare(expectedNumber, number)
                }
                val difference = abs(cursor.getLong(0) - start)
                if (!matches || difference >= distance) continue
                val result = when (cursor.getInt(2)) {
                    Calls.MISSED_TYPE -> CompletedCall("missed", null)
                    Calls.REJECTED_TYPE -> CompletedCall("declined", null)
                    else -> CompletedCall("answered", cursor.getInt(3).coerceAtLeast(0))
                }
                nearest = result
                distance = difference
            }
            nearest
        }
    } catch (_: RuntimeException) {
        null
    }
}
