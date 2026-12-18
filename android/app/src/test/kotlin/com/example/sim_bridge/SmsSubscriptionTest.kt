package com.example.sim_bridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class SmsSubscriptionTest {
    private val active = mapOf(2 to 0, 4 to 1)

    @Test fun jazzOnlyExcludesThe9771ReplyReceivedOnZong() {
        assertNull(resolveSmsSubscription(2, active, listOf(4), emptyList(), false))
        assertEquals(2, resolveSmsSubscription(2, active, listOf(2), emptyList(), false))
    }

    @Test fun allSimsAcceptsEitherActualReceivingSubscription() {
        assertEquals(4, resolveSmsSubscription(2, active, listOf(4), emptyList(), true))
        assertEquals(2, resolveSmsSubscription(2, active, listOf(2), emptyList(), true))
    }

    @Test fun invalidOemPlaceholderDoesNotHideAValidSubscriptionOrSlot() {
        assertEquals(4, resolveSmsSubscription(2, active, listOf(-1, 4), emptyList(), true))
        assertEquals(4, resolveSmsSubscription(2, active, listOf(-1), listOf(1), true))
        assertEquals(2, resolveSmsSubscription(2, active, emptyList(), listOf(0), false))
    }

    @Test fun ambiguousMetadataDefersToInboxInsteadOfGuessing() {
        assertNull(resolveSmsSubscription(2, active, listOf(2, 4), emptyList(), true))
        assertNull(resolveSmsSubscription(2, active, listOf(4), listOf(0), true))
        assertNull(resolveSmsSubscription(2, active, emptyList(), emptyList(), true))
        assertNull(resolveSmsSubscription(2, active, listOf(999), listOf(8), true))
    }
    @Test fun sendingToZongNeverFallsBackToJazz() {
        val keys = mapOf(2 to "jazz-key", 4 to "zong-key")
        assertEquals(4, resolveSendingSubscription(4, "zong-key", 2, keys))
        assertEquals(2, resolveSendingSubscription(2, "jazz-key", 2, keys))
        assertNull(resolveSendingSubscription(4, "zong-key", 2, mapOf(2 to "jazz-key")))
        assertNull(resolveSendingSubscription(4, "old-zong-key", 2, keys))
    }

    @Test fun shortCodesAndPhoneNumbersCanReceiveReplies() {
        org.junit.Assert.assertTrue(isSmsRecipient("9771"))
        org.junit.Assert.assertTrue(isSmsRecipient("+923001234567"))
        org.junit.Assert.assertFalse(isSmsRecipient("JAZZ"))
        org.junit.Assert.assertFalse(isSmsRecipient("*123#"))
        org.junit.Assert.assertFalse(isSmsRecipient("+9771"))
    }

}
