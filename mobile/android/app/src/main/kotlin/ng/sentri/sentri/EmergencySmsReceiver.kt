package ng.sentri.sentri

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.provider.Telephony
import android.telephony.SmsMessage
import android.util.Log

/**
 * Receives a Sentri emergency text over the carrier's own signal, with NO
 * mobile data or internet. This is the receiving half of the offline SOS path:
 * the sender's phone hands one multipart text per contact to SmsManager, and
 * this receiver turns an incoming "SOS via Sentri" text into the same full
 * emergency alarm the server push would raise.
 *
 * Everything outside that prefix is ignored — Sentri never reads or stores
 * ordinary messages. Exceptions are caught because a throw from onReceive can
 * kill the process for every other app component.
 */
class EmergencySmsReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action
        if (action != Telephony.Sms.Intents.SMS_RECEIVED_ACTION && action != LEGACY_SMS_RECEIVED) return

        // The receiver does a little work (notification + starting the shared
        // engine) that can outlive onReceive; goAsync keeps the process alive
        // until SentriEngine has finished delivering to Dart.
        val result = goAsync()
        try {
            val messages = Telephony.Sms.Intents.getMessagesFromIntent(intent) ?: legacyMessages(intent)
            if (messages.isNullOrEmpty()) {
                result.finish()
                return
            }
            val sender = messages.first().displayOriginatingAddress.orEmpty()
            val body = messages.joinToString("") { it.messageBody.orEmpty() }
            if (sender.isEmpty() || !body.trim().startsWith(SOS_PREFIX, ignoreCase = true)) {
                result.finish()
                return
            }
            val timestamp = messages.first().timestampMillis
            SentriEngine.emergencyReceived(context.applicationContext, sender, body, timestamp) {
                result.finish()
            }
        } catch (t: Throwable) {
            Log.e("Sentri", "incoming emergency SMS failed", t)
            try {
                result.finish()
            } catch (_: Throwable) {
                // Already finished by the delivery callback.
            }
        }
    }

    /** Fallback for OEM broadcasts that still use the pre-KitKat "pdus" extra without the helper. */
    private fun legacyMessages(intent: Intent): Array<SmsMessage>? {
        @Suppress("DEPRECATION")
        val pdus = intent.extras?.get("pdus") as? Array<*> ?: return null
        return pdus.mapNotNull { pdu ->
            @Suppress("DEPRECATION")
            (pdu as? ByteArray)?.let { SmsMessage.createFromPdu(it) }
        }.toTypedArray().ifEmpty { null }
    }

    companion object {
        const val SOS_PREFIX = "SOS via Sentri"
        private const val LEGACY_SMS_RECEIVED = "android.intent.action.SMS_RECEIVED"
    }
}
