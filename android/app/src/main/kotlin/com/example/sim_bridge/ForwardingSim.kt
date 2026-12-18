package com.example.sim_bridge

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.telephony.SubscriptionInfo
import android.telephony.SubscriptionManager
import java.util.UUID

internal object ForwardingSim {
    private fun preferences(context: Context) =
        context.getSharedPreferences("sim_bridge_selected_sim", Context.MODE_PRIVATE)

    fun subscriptions(context: Context): List<SubscriptionInfo> {
        if (context.checkSelfPermission(Manifest.permission.READ_PHONE_STATE) != PackageManager.PERMISSION_GRANTED) return emptyList()
        return try {
            context.getSystemService(SubscriptionManager::class.java).activeSubscriptionInfoList.orEmpty()
        } catch (_: SecurityException) {
            emptyList()
        }
    }

    fun selected(context: Context): Int? {
        val id = preferences(context).getInt("subscription", -1)
        return id.takeIf { candidate -> subscriptions(context).any { it.subscriptionId == candidate } }
    }

    fun revision(context: Context): String = preferences(context).getString("revision", "").orEmpty()

    fun select(context: Context, id: Int): Boolean {
        require(subscriptions(context).any { it.subscriptionId == id }) { "Choose an active SIM." }
        if (selected(context) == id) return true
        val saved = preferences(context).edit()
            .putInt("subscription", id)
            .putString("revision", UUID.randomUUID().toString()).commit()
        if (saved) {
            SmsForwarding.clearActiveCall(context)
            CallMonitorService.update(context)
            if (RemoteSms.enabled(context)) RemoteSms.kick(context)
        }
        return saved
    }

    fun senderKey(context: Context, id: Int): String = synchronized(this) {
        val key = "sender_key_$id"
        preferences(context).getString(key, null) ?: UUID.randomUUID().toString().also {
            check(preferences(context).edit().putString(key, it).commit())
        }
    }

    fun senderSims(context: Context): List<Map<String, Any>> = subscriptions(context).map {
        mapOf("id" to it.subscriptionId,
            "label" to "${it.displayName} - SIM ${it.simSlotIndex + 1}",
            "key" to senderKey(context, it.subscriptionId))
    }

    fun senderSignature(context: Context): String = subscriptions(context).sortedBy { it.subscriptionId }
        .joinToString("|") { "${it.subscriptionId}:${senderKey(context, it.subscriptionId)}" }

    fun allSms(context: Context): Boolean = preferences(context).getBoolean("all_sms", false)

    fun setAllSms(context: Context, enabled: Boolean): Boolean =
        preferences(context).edit().putBoolean("all_sms", enabled).commit()

    fun acceptsSms(context: Context, sub: Int): Boolean =
        subscriptions(context).any { it.subscriptionId == sub } &&
            (allSms(context) || selected(context) == sub)

    fun smsSubscription(context: Context, intent: Intent): Int? = resolveSmsSubscription(
        selected(context),
        subscriptions(context).associate { it.subscriptionId to it.simSlotIndex },
        listOf(SubscriptionManager.EXTRA_SUBSCRIPTION_INDEX, "subscription", "subscription_id")
            .filter(intent::hasExtra).map { intent.getIntExtra(it, -1) },
        listOf("android.telephony.extra.SLOT_INDEX", "slot", "slot_id", "phone")
            .filter(intent::hasExtra).map { intent.getIntExtra(it, -1) },
        true,
    )

    fun matches(context: Context, intent: Intent): Boolean {
        val selected = selected(context) ?: return false
        val active = subscriptions(context)
        val subscriptionKeys = listOf(
            SubscriptionManager.EXTRA_SUBSCRIPTION_INDEX,
            "subscription", "subscription_id",
        )
        val ids = subscriptionKeys.filter(intent::hasExtra)
            .map { intent.getIntExtra(it, -1) }
        if (ids.isNotEmpty()) return ids.all { it == selected }

        // Slot extras are zero-based. Never infer the receiving SIM from defaults.
        val slots = listOf("android.telephony.extra.SLOT_INDEX", "slot", "slot_id", "phone")
            .filter(intent::hasExtra).map { intent.getIntExtra(it, -1) }
        if (slots.isEmpty()) return false
        val chosenSlot = active.singleOrNull { it.subscriptionId == selected }?.simSlotIndex ?: return false
        return slots.all { it == chosenSlot }
    }

    fun state(context: Context): Map<String, Any?> = mapOf(
        "selected" to selected(context),
        "allSms" to allSms(context),
        "callAccount" to HistoryRecovery.selectedAccount(context),
        "callAccounts" to HistoryRecovery.accounts(context).map { mapOf("id" to it.first, "label" to it.second) },
        "sims" to subscriptions(context).map {
            mapOf("id" to it.subscriptionId, "label" to "${it.displayName} · SIM ${it.simSlotIndex + 1}")
        },
    )
}

// Never confuse a slot index with a subscription ID, or guess from the default SIM.
internal fun resolveSmsSubscription(
    selected: Int?, active: Map<Int, Int>, ids: List<Int>, slots: List<Int>, allSms: Boolean,
): Int? {
    val validIds = ids.filter { it in active }.distinct()
    if (validIds.size > 1) return null
    val validSlots = slots.filter { it >= 0 }.distinct()
    if (validSlots.size > 1) return null
    val sub = validIds.singleOrNull()
        ?: validSlots.singleOrNull()?.let { slot -> active.entries.singleOrNull { it.value == slot }?.key }
        ?: return null
    if (validSlots.isNotEmpty() && active[sub] != validSlots.single()) return null
    return sub.takeIf { allSms || it == selected }
}
