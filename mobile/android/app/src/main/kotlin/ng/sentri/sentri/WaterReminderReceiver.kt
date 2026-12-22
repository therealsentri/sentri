package ng.sentri.sentri

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationChannelCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat

/**
 * v43: the drink-water reminder as a NATIVE self-perpetuating alarm chain.
 *
 * Why this exists: the Dart side (push_service.dart) used to lay a chain of one-shot
 * alarms through flutter_local_notifications, and on several phones (notably Transsion
 * XOS / HiOS power managers) that chain was pruned to its FIRST link - one reminder
 * arrived, then silence. A receiver the system itself wakes, which re-arms the NEXT
 * alarm before returning, cannot be pruned that way: even if the process is killed
 * between alarms, the alarm clock entry lives in the system, and every firing re-seeds
 * the following one.
 *
 * The Dart side hands over (minutes, title, body) through the ng.sentri/water
 * MethodChannel; this class stores them in its own SharedPreferences, shows each
 * reminder through the 'sentri_health' channel, and schedules the next occurrence a
 * whole interval out. Status readback reports the stored pace and whether the system
 * still allows notifications, so the Health tab can keep showing the honest state.
 *
 * v45: the next alarm is laid through AlarmManager.setAlarmClock - an alarm-clock
 * entry is the one class of alarm power managers never prune (it is the alarm the
 * system shows in the status bar as the person's own). rearmIfStale tops the chain
 * back up when it actually starved, without ever pushing a healthy pace out.
 *
 * WaterBootReceiver re-seeds the chain after a reboot (alarms do not survive one).
 */
class WaterReminderReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ACTION_ALARM) return
        // An exception thrown out of a receiver's onReceive kills the process. This
        // one fires from the alarm system with the app closed, so it would read as
        // "Sentri keeps stopping" with no app on screen. Nothing here is worth that:
        // the chain is re-armed on the next app open or protection start either way.
        try {
            val p = prefs(context)
            val minutes = p.getInt(KEY_MINUTES, 0)
            if (minutes <= 0) return
            show(context, p.getString(KEY_TITLE, "") ?: "", p.getString(KEY_BODY, "") ?: "")
            // Re-arm FIRST-CLASS: the next reminder exists even if nothing else happens.
            scheduleNext(context)
        } catch (t: Throwable) {
            android.util.Log.e("Sentri", "water reminder failed", t)
        }
    }

    companion object {
        const val CHANNEL_ID = "sentri_health"
        const val ACTION_ALARM = "ng.sentri.sentri.WATER_ALARM"
        private const val REQUEST_CODE = 7301
        private const val KEY_MINUTES = "minutes"
        private const val KEY_TITLE = "title"
        private const val KEY_BODY = "body"
        private const val KEY_NEXT_AT = "nextAt"
        private const val KEY_USED_CLOCK = "usedClock"
        private const val PREFS = "sentri_water"

        internal fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

        /// Writes the pace and words, then schedules the FIRST occurrence one interval out.
        ///
        /// Idempotent on purpose: the Health tab re-arms the reminder on every app open,
        /// and a start that blindly rescheduled would push the next reminder a whole
        /// interval out every time - a person who opens the app often would starve the
        /// reminders. So a start whose pace AND words already match a live chain whose
        /// next alarm is still comfortably in the future leaves that chain alone; only
        /// a changed pace, new words, or a dead/expired chain re-seeds it.
        fun start(context: Context, minutes: Int, title: String, body: String) {
            val p = prefs(context)
            val same =
                p.getInt(KEY_MINUTES, 0) == minutes &&
                p.getString(KEY_TITLE, "") == title &&
                p.getString(KEY_BODY, "") == body
            if (!same) {
                p.edit()
                    .putInt(KEY_MINUTES, minutes)
                    .putString(KEY_TITLE, title)
                    .putString(KEY_BODY, body)
                    .apply()
                scheduleNext(context)
                return
            }
            // Same pace and words: only top the chain up if it actually starved
            // (overdue, or the OEM battery manager pruned the alarm-clock entry).
            // Never reschedule a healthy chain here - that would push the next
            // reminder a whole interval out every time the app is opened.
            rearmIfStale(context)
        }

        /// Schedules the next alarm one whole interval from now, exactly when the phone
        /// allows it, gently-inexact when it does not, and records the truth in prefs so
        /// the Dart side's status readback stays honest.
        fun scheduleNext(context: Context) {
            val p = prefs(context)
            val minutes = p.getInt(KEY_MINUTES, 0)
            if (minutes <= 0) return
            val at = System.currentTimeMillis() + minutes * 60_000L
            val pi = PendingIntent.getBroadcast(
                context,
                REQUEST_CODE,
                Intent(context, WaterReminderReceiver::class.java).setAction(ACTION_ALARM),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            val am = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
            var usedClock = false
            try {
                // v45: setAlarmClock FIRST. An alarm-clock entry is the class of alarm the
                // system shows the person (the alarm icon in the status bar), so power
                // managers on Transsion XOS / HiOS and friends treat it as the user's own
                // alarm and leave it alone - the setExactAndAllowWhileIdle entries were
                // the ones being pruned to silence after the first reminder. It needs no
                // extra permission, and the show-intent opens Sentri when the alarm icon
                // is tapped.
                val show = PendingIntent.getActivity(
                    context,
                    REQUEST_CODE,
                    Intent(context, MainActivity::class.java).setAction(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER),
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                )
                am.setAlarmClock(AlarmManager.AlarmClockInfo(at, show), pi)
                usedClock = true
            } catch (_: Exception) {
                val exactAllowed = if (Build.VERSION.SDK_INT >= 31) am.canScheduleExactAlarms() else true
                try {
                    if (exactAllowed) {
                        am.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, at, pi)
                    } else {
                        am.setWindow(AlarmManager.RTC_WAKEUP, at, 10 * 60_000L, pi)
                    }
                } catch (_: SecurityException) {
                    try {
                        am.setWindow(AlarmManager.RTC_WAKEUP, at, 10 * 60_000L, pi)
                    } catch (_: Exception) {
                    }
                }
            }
            p.edit()
                .putLong(KEY_NEXT_AT, at)
                .putInt(KEY_MINUTES, minutes)
                .putBoolean(KEY_USED_CLOCK, usedClock)
                .apply()
        }

        /// v45: tops the chain up ONLY when it has actually starved. Two starvations
        /// exist: the next firing time has passed (the phone slept deeper than the
        /// alarm, the clock was moved, a boot broadcast was dropped), or the OEM
        /// battery manager silently pruned the alarm-clock entry while the stored time
        /// still says the future - that second one is invisible to every timer, but
        /// visible to AlarmManager.nextAlarmClock, which lists the live alarm-clock
        /// entries the system is holding.
        ///
        /// Starvation-safe by construction: a healthy chain (stored time in the future
        /// and still visible in the system's alarm list) is left untouched, so calling
        /// this on every app open or every protection start can never push the next
        /// reminder a whole interval out.
        fun rearmIfStale(context: Context) {
            val p = prefs(context)
            if (p.getInt(KEY_MINUTES, 0) <= 0) return
            val nextAt = p.getLong(KEY_NEXT_AT, 0L)
            if (nextAt <= System.currentTimeMillis() + 60_000L) {
                scheduleNext(context)
                return
            }
            // Only a setAlarmClock entry can be checked against the system's list;
            // the fallback schedules cannot, so they only get the overdue check.
            if (!p.getBoolean(KEY_USED_CLOCK, false)) return
            val am = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
            val nc = am.nextAlarmClock
            // null, or the next alarm-clock firing sits AFTER ours: ours is gone and
            // needs re-seeding. An entry set for EARLIER belongs to another app, and
            // ours may still sit behind it - leave the chain alone rather than risk
            // pushing the pace out.
            val pruned = nc == null || nc.triggerTime > nextAt
            if (pruned) scheduleNext(context)
        }

        /// Cancels the pending alarm and clears the stored pace.
        fun stop(context: Context) {
            val am = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
            val pi = PendingIntent.getBroadcast(
                context,
                REQUEST_CODE,
                Intent(context, WaterReminderReceiver::class.java).setAction(ACTION_ALARM),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            try {
                am.cancel(pi)
            } catch (_: Exception) {
            }
            prefs(context).edit().putInt(KEY_MINUTES, 0).putLong(KEY_NEXT_AT, 0L).apply()
        }

        /// (pace, nextAt, notificationsAllowed) for the Dart status readback.
        fun status(context: Context): Map<String, Any> {
            val p = prefs(context)
            val nextAt = p.getLong(KEY_NEXT_AT, 0L)
            val minutes = p.getInt(KEY_MINUTES, 0)
            val live = minutes > 0 && nextAt > System.currentTimeMillis() - 60_000L
            return mapOf(
                "minutes" to (if (live) minutes else 0),
                "nextAt" to (if (live) nextAt else 0L),
                "notifications" to NotificationManagerCompat.from(context).areNotificationsEnabled()
            )
        }

        private fun show(context: Context, title: String, body: String) {
            val nm = NotificationManagerCompat.from(context)
            nm.createNotificationChannel(
                NotificationChannelCompat.Builder(CHANNEL_ID, NotificationManagerCompat.IMPORTANCE_HIGH)
                    .setName("Health")
                    .setDescription("Drink-water reminders and gentle heart-rate notes from your own Health tab.")
                    .build()
            )
            if (!nm.areNotificationsEnabled()) return
            val n = NotificationCompat.Builder(context, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_stat_sentri)
                .setContentTitle(title)
                .setContentText(body)
                .setStyle(NotificationCompat.BigTextStyle().bigText(body))
                .setAutoCancel(true)
                .build()
            try {
                nm.notify(7201, n)
            } catch (_: SecurityException) {
                // A refused notification permission must never stop the chain.
            }
        }
    }
}

/** Re-seeds the water chain after a reboot or an app update; alarms do not survive either. */
class WaterBootReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED && intent.action != Intent.ACTION_MY_PACKAGE_REPLACED) return
        // Re-seeding is best effort: a throw here would crash the phone on every boot.
        try {
            val p = WaterReminderReceiver.prefs(context)
            if (p.getInt("minutes", 0) > 0) {
                WaterReminderReceiver.scheduleNext(context)
            }
        } catch (t: Throwable) {
            android.util.Log.e("Sentri", "water chain re-seed failed", t)
        }
    }
}
