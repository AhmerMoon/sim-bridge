package com.example.sim_bridge

import android.Manifest
import android.content.pm.PackageManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var pendingPermission: MethodChannel.Result? = null

    override fun onResume() {
        super.onResume()
        runCatching {
            CallMonitorService.update(this)
            if (SmsForwarding.config(this) != null) {
                HistoryRecovery.schedule(this)
                HistoryRecovery.kick(this)
            }
            if (RemoteSms.enabled(this)) { RemoteSms.schedule(this); RemoteSms.kick(this) }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "sim_bridge/sms")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "requestPermission" -> requestAccess(arrayOf(Manifest.permission.RECEIVE_SMS), result)
                    "requestContacts" -> requestAccess(arrayOf(Manifest.permission.READ_CONTACTS), result)
                    "requestSim" -> requestAccess(arrayOf(Manifest.permission.READ_PHONE_STATE), result)
                    "requestHistory" -> requestAccess(arrayOf(Manifest.permission.READ_SMS), result)
                    "requestSendSms" -> requestAccess(arrayOf(Manifest.permission.SEND_SMS), result)
                    "remoteSmsStatus" -> result.success(RemoteSms.state(this))
                    "setRemoteSms" -> {
                        runCatching { RemoteSms.setEnabled(this, call.argument<Boolean>("enabled") == true) }.fold(
                            onSuccess = { result.success(RemoteSms.state(this)) },
                            onFailure = { result.error("sending", "Allow Send SMS, enable forwarding and select your SIM first.", null) }
                        )
                    }
                    "selectCallAccount" -> {
                        val id = call.argument<String>("id")
                        result.success(id != null && HistoryRecovery.selectAccount(this, id))
                    }
                    "recoverHistory" -> {
                        Thread {
                            try {
                                val counts = HistoryRecovery.recover(this)
                                runOnUiThread { result.success(mapOf("sms" to counts.first, "calls" to counts.second)) }
                            } catch (_: Exception) {
                                runOnUiThread { result.error("history", "History recovery failed. Check permissions and select the call SIM account.", null) }
                            }
                        }.start()
                    }
                    "setAllSms" -> {
                        if (ForwardingSim.setAllSms(this, call.argument<Boolean>("enabled") == true)) {
                            HistoryRecovery.kick(this)
                            result.success(ForwardingSim.state(this))
                        } else result.error("storage", "Could not save SMS SIM settings.", null)
                    }
                    "simState" -> result.success(ForwardingSim.state(this))
                    "selectSim" -> {
                        val id = call.argument<Int>("id")
                        if (id != null && runCatching { ForwardingSim.select(this, id) }.getOrDefault(false)) {
                            result.success(ForwardingSim.state(this))
                        } else {
                            result.error("sim", "Could not select that SIM. Refresh the SIM list.", null)
                        }
                    }
                    "requestCalls" -> requestAccess(callPermissions, result)
                    "status" -> result.success(isEnabled("sms") && hasSmsPermission(this))
                    "callsStatus" -> result.success(isEnabled("calls") && hasCallPermissions(this))
                    "deviceStatus" -> result.success(SmsForwarding.config(this) != null)
                    "forwardingBackend" -> result.success(
                        SmsForwarding.config(this)?.optString("endpoint")?.let {
                            if (it.endsWith("/api/firebase-bridge")) "firebase" else "unconfigured"
                        }
                    )
                    "finalizeFirebase" -> {
                        runCatching { SmsForwarding.finalizeFirebase(this) }.fold(
                            onSuccess = { ready ->
                                CallMonitorService.update(this)
                                if (SmsForwarding.config(this) != null) HistoryRecovery.schedule(this)
                                result.success(ready)
                            },
                            onFailure = { result.error("storage", "Could not finish forwarding setup.", null) }
                        )
                    }
                    "contactsStatus" -> result.success(hasContactsPermission(this))
                    "syncStatus" -> {
                        val settings = getSharedPreferences("sim_bridge_sync", MODE_PRIVATE)
                        result.success(mapOf(
                            "lastSync" to settings.getLong("last_sync", 0),
                            "httpStatus" to settings.getInt("http_status", 0),
                        ))
                    }
                    "enable" -> {
                        val feature = call.argument<String>("feature") ?: "sms"
                        val endpoint = call.argument<String>("endpoint")
                        val token = call.argument<String>("token")
                        val allowed = when (feature) {
                            "sms" -> hasSmsPermission(this)
                            "calls" -> hasCallPermissions(this)
                            else -> false
                        }
                        if (!allowed) {
                            result.error("setup", "Android permission is required.", null)
                            return@setMethodCallHandler
                        }
                        val saved = runCatching {
                            if (endpoint != null && token != null) {
                                SmsForwarding.enable(this, endpoint, token, feature)
                            } else {
                                SmsForwarding.setEnabled(this, feature, true)
                            }
                        }.getOrDefault(false)
                        if (saved) {
                            CallMonitorService.update(this)
                            HistoryRecovery.schedule(this)
                            if (RemoteSms.enabled(this)) RemoteSms.kick(this)
                            result.success(null)
                        }
                        else result.error("storage", "Could not save forwarding settings.", null)
                    }
                    "disable" -> {
                        val feature = call.argument<String>("feature")
                        val saved = runCatching {
                            if (feature == "sms" || feature == "calls") {
                                SmsForwarding.setEnabled(this, feature, false)
                            } else {
                                SmsForwarding.disable(this)
                            }
                        }.getOrDefault(false)
                        if (saved) {
                            CallMonitorService.update(this)
                            result.success(SmsForwarding.config(this) != null)
                        }
                        else result.error("storage", "Could not turn off forwarding.", null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun isEnabled(feature: String): Boolean =
        SmsForwarding.config(this)?.let { SmsForwarding.enabled(it, feature) } == true

    private fun requestAccess(permissions: Array<String>, result: MethodChannel.Result) {
        val missing = permissions.filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
        if (missing.isEmpty()) {
            result.success(true)
        } else if (pendingPermission == null) {
            pendingPermission = result
            requestPermissions(missing.toTypedArray(), 41)
        } else {
            result.error("pending", "An Android permission is already being requested.", null)
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 41) {
            pendingPermission?.success(grantResults.isNotEmpty() && grantResults.all {
                it == PackageManager.PERMISSION_GRANTED
            })
            pendingPermission = null
        }
    }
}
