package com.example.sim_bridge

import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.IBinder
import android.os.Handler
import android.os.Looper
import android.database.ContentObserver
import android.provider.CallLog
import android.telephony.PhoneStateListener
import android.telephony.TelephonyManager
import androidx.core.app.NotificationCompat
import android.app.NotificationChannel
import android.app.NotificationManager
import java.util.UUID
import org.json.JSONObject

@Suppress("DEPRECATION")
class CallMonitorService : Service() {
    private var manager: TelephonyManager? = null
    private var listener: PhoneStateListener? = null
    private var historyObserver: ContentObserver? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val config = SmsForwarding.config(this)
        val sub = ForwardingSim.selected(this)
        if (config == null || sub == null || !hasCallPermissions(this) ||
            !SmsForwarding.enabled(config, "calls")) {
            stopSelf()
            return START_NOT_STICKY
        }
        val notifications = getSystemService(NotificationManager::class.java)
        notifications.createNotificationChannel(NotificationChannel(
            "bridge_calls", "Call forwarding", NotificationManager.IMPORTANCE_LOW,
        ))
        startForeground(7302, NotificationCompat.Builder(this, "bridge_calls")
            .setSmallIcon(android.R.drawable.sym_call_incoming)
            .setContentTitle("Sim Bridge call forwarding")
            .setContentText("Listening for calls on your selected SIM")
            .setSilent(true).setOngoing(true).build())

        if (historyObserver == null) {
            historyObserver = object : ContentObserver(Handler(Looper.getMainLooper())) {
                override fun onChange(selfChange: Boolean) {
                    // Call-log writes are the durable fallback when an OEM omits
                    // phone-state broadcasts. This also captures answered calls.
                    HistoryRecovery.kick(this@CallMonitorService)
                }
            }
            contentResolver.registerContentObserver(CallLog.Calls.CONTENT_URI, true, historyObserver!!)
            HistoryRecovery.kick(this)
        }

        listener?.let { manager?.listen(it, PhoneStateListener.LISTEN_NONE) }
        manager = getSystemService(TelephonyManager::class.java).createForSubscriptionId(sub)
        listener = object : PhoneStateListener() {
            override fun onCallStateChanged(state: Int, phoneNumber: String?) {
                if (ForwardingSim.selected(this@CallMonitorService) != sub) return
                val current = SmsForwarding.config(this@CallMonitorService) ?: return
                if (!SmsForwarding.enabled(current, "calls")) return
                val active = SmsForwarding.activeCall(this@CallMonitorService)
                    ?.takeIf { it.optString("simRevision") == ForwardingSim.revision(this@CallMonitorService) }
                if (state == TelephonyManager.CALL_STATE_RINGING) {
                    if (active != null && System.currentTimeMillis() - active.optLong("receivedAt") < 3600000) return
                    val now = System.currentTimeMillis()
                    val event = JSONObject()
                        .put("action", "call")
                        .put("id", HistoryRecovery.callId(sub, now, phoneNumber.orEmpty()))
                        .put("status", "ringing")
                        .put("receivedAt", now)
                        .put("number", phoneNumber?.take(64)?.takeIf(String::isNotBlank) ?: JSONObject.NULL)
                        .put("generation", current.getString("generation"))
                        .put("simRevision", ForwardingSim.revision(this@CallMonitorService))
                    if (SmsForwarding.saveActiveCall(this@CallMonitorService, event)) {
                        enqueueForwarding(this@CallMonitorService, event, current)
                    }
                } else if (state == TelephonyManager.CALL_STATE_IDLE && active != null) {
                    enqueueForwarding(this@CallMonitorService, active, current, resolveCall = true)
                    SmsForwarding.clearActiveCall(this@CallMonitorService)
                }
            }
        }
        manager?.listen(listener, PhoneStateListener.LISTEN_CALL_STATE)
        return START_STICKY
    }

    override fun onDestroy() {
        listener?.let { manager?.listen(it, PhoneStateListener.LISTEN_NONE) }
        historyObserver?.let { contentResolver.unregisterContentObserver(it) }
        historyObserver = null
        super.onDestroy()
    }

    companion object {
        fun update(context: Context) {
            val config = SmsForwarding.config(context)
            val enabled = config != null && SmsForwarding.enabled(config, "calls") &&
                ForwardingSim.selected(context) != null && hasCallPermissions(context)
            val intent = Intent(context, CallMonitorService::class.java)
            if (enabled) context.startForegroundService(intent)
            else context.stopService(intent)
        }
    }
}
