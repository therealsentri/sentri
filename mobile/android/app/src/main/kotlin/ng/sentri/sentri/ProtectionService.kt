package ng.sentri.sentri

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.hardware.SensorManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log

/**
 * The always-on part. Keeps the process alive and listens for shake / screen-toggle gestures and
 * hosts the floating button. (Volume gestures are handled by the accessibility service.)
 *
 * The notification is deliberately bland ("Sentri protection is on"), hidden on the lock screen,
 * silent, and never mentions an alert.
 */
class ProtectionService : Service() {
    private var shake: ShakeDetector? = null
    private var power: ScreenToggleDetector? = null
    private var floating: FloatingButton? = null
    private var wake: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // If startAsForeground could not reach startForeground() the system kills the
        // process a few seconds later with RemoteServiceException. Stop at once instead:
        // stopping before the deadline cancels it.
        try { startAsForeground() } catch (t: Throwable) { Log.e("Sentri", "foreground failed", t); stopSelf() }
        // Anything thrown here used to kill the process; START_STICKY then respawned it,
        // producing the "Sentri keeps stopping" loop. Never let a preference/overlay
        // failure take the whole app down.
        try { applyPrefs() } catch (t: Throwable) { Log.e("Sentri", "applyPrefs failed", t) }
        return START_STICKY
    }

    private fun startAsForeground() {
        // startForegroundService() is already in flight: whatever happens while the
        // notification is being built, startForeground() MUST be reached within the
        // system's few-second deadline or the whole app crashes
        // ("Context.startForegroundService() did not then call Service.startForeground()").
        val n = buildNotification() ?: Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_sentri)
            .setContentTitle(getString(R.string.protection_on))
            .build()
        try {
            if (Build.VERSION.SDK_INT >= 34) {
                startForeground(NOTIF_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
            } else {
                startForeground(NOTIF_ID, n)
            }
        } catch (e: Exception) {
            Log.e("Sentri", "could not start foreground", e)
            stopSelf()
        }
    }

    /** The normal status notification, or null if any step refused - never throws. */
    private fun buildNotification(): Notification? = try {
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(
            NotificationChannel(CHANNEL, getString(R.string.protection_channel), NotificationManager.IMPORTANCE_LOW).apply {
                lockscreenVisibility = Notification.VISIBILITY_SECRET
                setShowBadge(false)
            },
        )
        val open = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE,
        )
        Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_sentri)
            .setContentTitle(getString(R.string.protection_on))
            .setOngoing(true)
            .setVisibility(Notification.VISIBILITY_SECRET)
            .setContentIntent(open)
            .build()
    } catch (t: Throwable) {
        Log.e("Sentri", "notification build failed", t)
        null
    }

    private fun applyPrefs() {
        val p = Prefs.load(this)
        if (!p.enabled) {
            AlertKeepalive.cancel(this)
            stopSelf()
            return
        }
        val sm = getSystemService(Context.SENSOR_SERVICE) as? SensorManager
        // The app itself replays a stored alert on start/connectivity. Native must never
        // fire "resume" on every service restart or keep-alive tick: that made an old
        // 24-hour marker start a fresh SOS with no gesture from the person.
        try { SentriEngine.get(this) } catch (t: Throwable) { Log.e("Sentri", "engine init failed", t) }

        // v45: the drink-water chain tops itself up here too. ProtectionService starts
        // on boot and whenever protection is toggled, and WaterReminderReceiver.rearmIfStale
        // only schedules when the chain actually starved (firing time passed, or the OEM
        // battery manager pruned the alarm-clock entry) - a healthy pace is untouched.
        WaterReminderReceiver.rearmIfStale(this)

        // v46: the trigger keep-alive is armed here (and re-armed by its own alarm and on
        // boot), so a battery manager that killed this service is corrected within fifteen
        // minutes - the emergency gestures keep working with the app not opened for days.
        AlertKeepalive.arm(this)

        // Without this, many phones stop delivering motion events once the screen has been off for a while.
        if (p.power) holdWake() else releaseWake()

        if (sm != null) shake?.unregister(sm)
        shake = null
        // v90p: a deliberate SOS shake now needs FOUR very hard shakes — the old
        // three-at-2.7 g fired emergencies by themselves (walking with the phone,
        // a bumpy ride). Emergency triggers must never be ambiguous.
        if (p.shake && sm != null) shake = ShakeDetector(p.shakeSensitivity) { TriggerDispatcher.fire(this, "shake") }.also { it.register(sm) }

        power?.unregister(this); power = null
        // v44: the press count is the person's own choice (3..6), so the alert only goes off on
        // the number of presses they decided on.
        if (p.power) power = ScreenToggleDetector(onTrigger = { TriggerDispatcher.fire(this, "power") }, presses = p.powerPresses).also { it.register(this) }

        if (p.floating) {
            try {
                if (floating == null) floating = FloatingButton(this)
                floating?.show()
            } catch (t: Throwable) {
                Log.e("Sentri", "overlay unavailable", t)
            }
        } else {
            try { floating?.hide() } catch (_: Throwable) {}
        }
    }

    private fun holdWake() {
        if (wake?.isHeld == true) return
        try {
            wake = getSystemService(PowerManager::class.java)
                ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "sentri:protection")
                ?.apply { setReferenceCounted(false); acquire() }
        } catch (t: Throwable) { Log.e("Sentri", "wake lock unavailable", t) }
    }

    private fun releaseWake() {
        wake?.takeIf { it.isHeld }?.release()
        wake = null
    }

    override fun onDestroy() {
        // An exception thrown while tearing the service down propagates out of the
        // service lifecycle and kills the process; nothing here is worth that.
        try {
            releaseWake()
            val sm = getSystemService(Context.SENSOR_SERVICE) as? SensorManager
            if (sm != null) shake?.unregister(sm)
            power?.unregister(this)
            floating?.hide()
        } catch (t: Throwable) {
            Log.e("Sentri", "service teardown failed", t)
        }
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL = "protection"
        private const val NOTIF_ID = 1001

        fun start(ctx: Context) {
            ctx.startForegroundService(Intent(ctx, ProtectionService::class.java))
        }

        fun stop(ctx: Context) {
            ctx.stopService(Intent(ctx, ProtectionService::class.java))
        }
    }
}
