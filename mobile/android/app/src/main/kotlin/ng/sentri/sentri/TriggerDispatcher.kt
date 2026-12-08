package ng.sentri.sentri

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.util.Log

/**
 * One place that turns "a trigger fired" into "the alert is running, and the screen is shown if it can be".
 *
 * The foreground service, accessibility service, overlay button and quick-settings tile all end
 * here. Starting an activity from the background is normally blocked on Android 10+, but it is
 * allowed for apps holding the "display over other apps" permission, which Sentri asks for.
 * The activity is set to show over the lock screen.
 *
 * v90: GESTURE triggers (power presses, shake, volume combo, the floating SOS button) now get a
 * FIVE-SECOND CANCEL WINDOW before anything is sent - two warning buzzes and a heads-up card with
 * a big CANCEL button. A pocket, a lock/unlock dance or a bumped phone used to fire real emergency
 * texts to real people with no chance to stop them; now accidental events die in the countdown and
 * a genuinely urgent person simply does nothing - the alert goes out by itself after five seconds.
 * Deliberate taps (widget, quick-settings tile) skip the countdown entirely.
 */
object TriggerDispatcher {
    const val ACTION_TRIGGER = "ng.sentri.sentri.TRIGGER"
    const val ACTION_CANCEL_COUNTDOWN = "ng.sentri.sentri.CANCEL_COUNTDOWN"
    const val EXTRA_TYPE = "type"
    private const val DEBOUNCE_MS = 8_000L
    private const val COUNTDOWN_MS = 5_000L

    /** Triggers a person can set off by accident get the cancel window. */
    private val GESTURES = setOf("power", "shake", "volume", "floating")

    private var lastFiredAt = 0L
    private val countHandler = Handler(Looper.getMainLooper())
    private var running: Runnable? = null
    private var cancelled = true

    /** False if a trigger fired a moment ago (e.g. shake and volume together): don't relaunch the screen. */
    @Synchronized
    fun claim(): Boolean {
        val now = System.currentTimeMillis()
        if (now - lastFiredAt < DEBOUNCE_MS) return false
        lastFiredAt = now
        return true
    }

    /** Brings the app to the front (over the lock screen). It only shows the alert; it does not start it. */
    fun intentFor(context: Context, type: String): Intent =
        Intent(context, MainActivity::class.java).apply {
            action = ACTION_TRIGGER
            putExtra(EXTRA_TYPE, type)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
        }

    /**
     * Starts the alert right now, with no screen: the always-on engine runs the alert in Dart (location,
     * server call, tracking) while the phone is still asleep. Returns false if one just fired.
     */
    fun begin(context: Context, type: String): Boolean {
        // "resume" used to bypass the debounce entirely: a single stored marker replayed on every
        // boot, service restart and keep-alive, which started emergencies with no gesture. Native
        // never initiates replay - Dart owns it on app start / connectivity restore.
        if (type == "resume") return false
        if (!claim()) return false
        Log.i("Sentri", "trigger fired: $type")
        SentriEngine.deliver(context, type)
        return true
    }

    /** Starts the alert, then tries to show the cancel-PIN screen. */
    fun fire(context: Context, type: String) {
        if (type == "resume") return
        if (!claim()) return
        if (type in GESTURES) {
            armCountdown(context, type)
        } else {
            Log.i("Sentri", "trigger fired: $type")
            SentriEngine.deliver(context, type)
        }
        showScreen(context, type)
    }

    private fun armCountdown(context: Context, type: String) {
        cancelPending(context) // one countdown at a time, cleanly torn down
        cancelled = false
        buzz(context)
        val r = Runnable {
            val wasCancelled = cancelled
            cancelPending(context)
            if (!wasCancelled) {
                Log.i("Sentri", "countdown finished: $type")
                SentriEngine.deliver(context, type)
            } else {
                Log.i("Sentri", "countdown cancelled ($type) - nothing was sent")
            }
        }
        running = r
        countHandler.postDelayed(r, COUNTDOWN_MS)
    }

    /** The card's CANCEL button (and the in-app one) calls this. Nothing is ever sent. */
    fun cancelPending(context: Context) {
        cancelled = true
        running?.let { countHandler.removeCallbacks(it) }
        running = null
        try {
            context.getSystemService(NotificationManager::class.java)?.cancel(ALERT_NOTIF_ID)
        } catch (_: Throwable) {}
    }

    /** Two short warning buzzes: unmistakable, but not a siren. */
    private fun buzz(context: Context) {
        try {
            val v = if (Build.VERSION.SDK_INT >= 31) {
                (context.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as VibratorManager).defaultVibrator
            } else {
                @Suppress("DEPRECATION") context.getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
            }
            v.vibrate(VibrationEffect.createWaveform(longArrayOf(0, 120, 160, 120), -1))
        } catch (_: Throwable) {
        }
    }

    /**
     * The activity start is the normal way to wake the screen. A full-screen notification is the backup
     * for phones that block background activity starts. Neither is needed for the alert to go out.
     * While a gesture countdown is running, the card carries the CANCEL action.
     */
    fun showScreen(context: Context, type: String) {
        val intent = intentFor(context, type)
        try {
            context.startActivity(intent)
        } catch (e: Exception) {
            Log.w("Sentri", "could not open the alert screen", e)
        }
        try {
            val nm = context.getSystemService(NotificationManager::class.java)
            nm.createNotificationChannel(
                NotificationChannel(ALERT_CHANNEL, context.getString(R.string.alert_channel), NotificationManager.IMPORTANCE_HIGH).apply {
                    lockscreenVisibility = Notification.VISIBILITY_SECRET
                    setShowBadge(false)
                    setSound(null, null)
                },
            )
            val pi = PendingIntent.getActivity(context, 1, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            val cancelPi = PendingIntent.getBroadcast(
                context, 2,
                Intent(context, CancelCountdownReceiver::class.java).setAction(ACTION_CANCEL_COUNTDOWN),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val counting = type in GESTURES
            val n = Notification.Builder(context, ALERT_CHANNEL)
                .setSmallIcon(R.drawable.ic_stat_sentri)
                .setContentTitle(context.getString(if (counting) R.string.countdown_title else R.string.alert_open))
                .setCategory(Notification.CATEGORY_CALL)
                .setVisibility(Notification.VISIBILITY_SECRET)
                .setFullScreenIntent(pi, true)
                .setContentIntent(pi)
                .setAutoCancel(true)
                .setTimeoutAfter(if (counting) COUNTDOWN_MS + 1_000L else 20_000L)
                .apply {
                    if (counting) {
                        val cancelAction = Notification.Action.Builder(
                            android.graphics.drawable.Icon.createWithResource(context, R.drawable.ic_stat_sentri),
                            context.getString(R.string.countdown_cancel),
                            cancelPi,
                        ).build()
                        addAction(cancelAction)
                    }
                }
                .build()
            nm.notify(ALERT_NOTIF_ID, n)
        } catch (e: Exception) {
            Log.w("Sentri", "could not post the alert notification", e)
        }
    }

    private const val ALERT_CHANNEL = "alert_screen"
    private const val ALERT_NOTIF_ID = 1002
}

/** The card's CANCEL button lands here; the countdown dies and nothing is sent. */
class CancelCountdownReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == TriggerDispatcher.ACTION_CANCEL_COUNTDOWN) {
            Log.i("Sentri", "emergency cancelled from the countdown card")
            TriggerDispatcher.cancelPending(context)
        }
    }
}
