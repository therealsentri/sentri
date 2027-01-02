package ng.sentri.sentri

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.telephony.SmsManager
import android.util.Log
import android.widget.RemoteViews
import androidx.core.app.NotificationCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/**
 * The one Flutter engine for the whole app, created by whoever needs it first.
 *
 * Why: a gesture on a sleeping phone has to start the alert at once. The always-on service creates
 * this engine ahead of time, so Dart (and the alert logic in it) is already running with no screen.
 * When a trigger fires, native code tells Dart straight away; the alert starts on the server while the
 * activity is still waking up. MainActivity then attaches to this same engine, so the cancel-PIN screen
 * shows the alert that is already running instead of starting a second one.
 */
object SentriEngine {
    private const val CACHE_KEY = "sentri_main"
    private const val CHANNEL = "ng.sentri/native"
    private val main = Handler(Looper.getMainLooper())

    private var channel: MethodChannel? = null

    /** True once Dart has registered its handlers (it calls takePendingTrigger during start-up). */
    @Volatile private var dartReady = false

    /** A trigger that arrived before Dart was ready; Dart collects it with takePendingTrigger. */
    @Volatile private var pending: String? = null

    /** An incoming SOS SMS that arrived while Dart was not ready; takePendingSos delivers it. */
    @Volatile private var pendingSos: Map<String, Any>? = null

    /** Must run on the main thread. Safe to call many times. */
    fun get(context: Context): FlutterEngine {
        FlutterEngineCache.getInstance().get(CACHE_KEY)?.let { return it }
        val app = context.applicationContext
        val engine = FlutterEngine(app) // also registers the Flutter plugins
        dartReady = false
        install(app, engine)
        try {
            engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        } catch (t: Throwable) {
            // A Dart startup that cannot run must not kill the process it started
            // from (a receiver or the service): drop the broken engine so the next
            // app open builds a fresh one, and report the state through the channel.
            Log.e("SentriEngine", "dart entrypoint failed", t)
            FlutterEngineCache.getInstance().remove(CACHE_KEY)
            engine.destroy()
            throw t
        }
        FlutterEngineCache.getInstance().put(CACHE_KEY, engine)
        return engine
    }

    /** Hands a trigger to Dart: now if it is running, otherwise when it asks. Works with no activity. */
    fun deliver(context: Context, type: String) {
        main.post {
            // Anything thrown here runs on the main looper OUTSIDE the caller's
            // try/catch and would kill the process ("Sentri keeps stopping").
            // Keep the trigger for the next poll instead of crashing.
            try {
                val engine = get(context)
                val ch = channel
                if (dartReady && ch != null && engine.dartExecutor.isExecutingDart) {
                    ch.invokeMethod("onTrigger", type)
                } else {
                    pending = type
                }
            } catch (t: Throwable) {
                Log.e("SentriEngine", "delivery failed for $type", t)
                pending = type
            }
        }
    }

    private fun install(app: Context, engine: FlutterEngine) {
        val ch = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
        channel = ch
        ch.setMethodCallHandler { call, result ->
            when (call.method) {
                "takePendingTrigger" -> {
                    dartReady = true
                    val p = pending
                    pending = null
                    result.success(p)
                }
                // Incoming SOS SMS: Dart drains the cache on start-up when the
                // text arrived while the app was closed or still booting.
                "takePendingSos" -> {
                    dartReady = true
                    result.success(takePendingSos(app))
                }
                "startProtection" -> {
                    Prefs.save(
                        app,
                        Prefs.Triggers(
                            enabled = true,
                            volume = call.argument<Boolean>("volume") ?: true,
                            power = call.argument<Boolean>("power") ?: false,
                            floating = call.argument<Boolean>("floating") ?: true,
                            powerPresses = (call.argument<Int>("presses") ?: 4).coerceIn(3, 6),
                        ),
                    )
                    try {
                        ProtectionService.start(app)
                        result.success(null)
                    } catch (t: Throwable) {
                        Log.e("Sentri", "startProtection failed", t)
                        result.error("start_failed", t.message, null)
                    }
                }
                "stopProtection" -> {
                    Prefs.save(app, Prefs.load(app).copy(enabled = false))
                    ProtectionService.stop(app)
                    result.success(null)
                }
                "permissions" -> result.success(
                    mapOf(
                        "overlay" to Settings.canDrawOverlays(app),
                        "accessibility" to accessibilityEnabled(app),
                        "battery" to (app.getSystemService(PowerManager::class.java)?.isIgnoringBatteryOptimizations(app.packageName) ?: false),
                        "backgroundLocation" to (app.checkSelfPermission(Manifest.permission.ACCESS_BACKGROUND_LOCATION) == PackageManager.PERMISSION_GRANTED),
                    ),
                )
                "openSettings" -> {
                    openSettings(app, call.arguments as? String ?: "app")
                    result.success(null)
                }
                // v90: chat voice notes + the SOS countdown cancel, on the
                // channel Dart's NativeBridge actually calls (they used to
                // live on the water channel, which nothing calls — so recording
                // never started). Works with no activity on screen, too.
                "cancelSos" -> {
                    TriggerDispatcher.cancelPending(app)
                    result.success(null)
                }
                "startVoiceNote" -> result.success(VoiceNotes.start(app))
                "stopVoiceNote" -> result.success(VoiceNotes.stop())
                "voiceLevel" -> result.success(VoiceNotes.level())
                // Designed Duolingo-style notification card for engagement nudges,
                // inbox messages, battery notes and everyday alerts.
                "showDesignedNotification" -> {
                    try {
                        showDesignedNotification(
                            app,
                            call.argument<String>("title").orEmpty(),
                            call.argument<String>("body").orEmpty(),
                            call.argument<String>("tag") ?: "engagement",
                            call.argument<Int>("progress") ?: 0,
                            call.argument<Boolean>("urgent") == true,
                            call.argument<String>("badge") ?: "🔥",
                            call.argument<String>("level") ?: "YOUR PROGRESS",
                        )
                        result.success(null)
                    } catch (t: Throwable) {
                        Log.e("Sentri", "designed notification failed", t)
                        result.success(null)
                    }
                }
                // Caches the newest REAL leaderboard nudge for the native
                // keep-alive alarm, so Duolingo-style reminders fire even when
                // the person has not opened Sentri for hours.
                "cacheNudge" -> {
                    cacheNudge(
                        app,
                        call.argument<String>("title").orEmpty(),
                        call.argument<String>("body").orEmpty(),
                        call.argument<Int>("progress") ?: 0,
                        call.argument<String>("badge") ?: "🔥",
                    )
                    result.success(null)
                }
                // Offline SOS: one carrier text per emergency contact. Works with
                // no mobile data whenever the phone has network signal. True means
                // only that the carrier accepted the text, NEVER that it arrived.
                "sendEmergencySms" -> {
                    val phone = call.argument<String>("phone")?.trim().orEmpty()
                    val body = call.argument<String>("body").orEmpty()
                    result.success(phone.isNotEmpty() && body.isNotEmpty() && sendEmergencySms(app, phone, body))
                }
                // Loud local alarm, started only AFTER the 5 s cancel window and
                // only while the server is unreachable; stopped on cancel, duress
                // or explicit dismiss. Never starts during countdown or duress.
                "startLocalSiren" -> {
                    try {
                        startLocalSiren(app)
                    } catch (t: Throwable) {
                        Log.e("Sentri", "startLocalSiren failed", t)
                    }
                    result.success(null)
                }
                "stopLocalSiren" -> {
                    try {
                        app.getSystemService(NotificationManager::class.java)?.cancel(SIREN_NOTIF_ID)
                    } catch (t: Throwable) {
                        Log.e("Sentri", "stopLocalSiren failed", t)
                    }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    /**
     * An "SOS via Sentri" text arrived over the carrier signal with no data.
     * Three jobs, in order:
     *  1. Raise the full emergency alarm natively — works even with no app open
     *     and before Dart has registered its handlers.
     *  2. Cache the payload for [takePendingSos] so a cold-started app replays
     *     the alarm into Dart (and survives the process being killed).
     *  3. Hand it to Dart right away when Dart is already running.
     *
     * [onDone] lets [EmergencySmsReceiver] hold goAsync until delivery finishes.
     */
    fun emergencyReceived(
        context: Context,
        from: String,
        body: String,
        timestamp: Long = System.currentTimeMillis(),
        onDone: (() -> Unit)? = null,
    ) {
        val app = context.applicationContext
        val payload = mapOf("from" to from, "body" to body, "timestamp" to timestamp)
        try {
            showIncomingSosAlarm(app, from, body)
        } catch (t: Throwable) {
            Log.e("Sentri", "incoming SOS alarm failed", t)
        }
        pendingSos = payload
        try {
            app.getSharedPreferences(SOS_PREFS, Context.MODE_PRIVATE).edit()
                .putString("from", from)
                .putString("body", body)
                .putLong("timestamp", timestamp)
                .apply()
        } catch (t: Throwable) {
            Log.e("Sentri", "incoming SOS cache failed", t)
        }
        main.post {
            try {
                val engine = get(app)
                val ch = channel
                if (dartReady && ch != null && engine.dartExecutor.isExecutingDart) {
                    ch.invokeMethod("onIncomingSos", payload)
                    // Dart has it now: don't replay the same alarm on the next open.
                    pendingSos = null
                    clearPendingSos(app)
                }
            } catch (t: Throwable) {
                Log.e("Sentri", "incoming SOS Dart delivery failed", t)
            } finally {
                onDone?.invoke()
            }
        }
    }

    /** Returns and clears the pending incoming SOS, if any. Called from Dart on start-up. */
    private fun takePendingSos(app: Context): Map<String, Any>? {
        val cached = pendingSos
        pendingSos = null
        if (cached != null) {
            clearPendingSos(app)
            return cached
        }
        return try {
            val p = app.getSharedPreferences(SOS_PREFS, Context.MODE_PRIVATE)
            if (!p.contains("body")) return null
            val from = p.getString("from", "") ?: ""
            val body = p.getString("body", "") ?: ""
            val timestamp = p.getLong("timestamp", System.currentTimeMillis())
            clearPendingSos(app)
            if (body.isEmpty()) null else mapOf("from" to from, "body" to body, "timestamp" to timestamp)
        } catch (t: Throwable) {
            Log.e("Sentri", "takePendingSos failed", t)
            null
        }
    }

    private fun clearPendingSos(app: Context) {
        try {
            app.getSharedPreferences(SOS_PREFS, Context.MODE_PRIVATE).edit().clear().apply()
        } catch (t: Throwable) {
            Log.e("Sentri", "clearPendingSos failed", t)
        }
    }

    /** Full, loud, vibrating lock-screen alarm for an SOS text from another Sentri phone. */
    private fun showIncomingSosAlarm(app: Context, from: String, body: String) {
        val nm = app.getSystemService(NotificationManager::class.java) ?: return
        val alarmUri = Settings.System.DEFAULT_ALARM_ALERT_URI
        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_ALARM)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()
        val pattern = longArrayOf(0, 900, 200, 900, 200, 900, 200, 900, 200, 900)
        if (Build.VERSION.SDK_INT >= 26) {
            nm.createNotificationChannel(
                NotificationChannel(INCOMING_SOS_CHANNEL, "Emergency SOS received", NotificationManager.IMPORTANCE_HIGH).apply {
                    description = "Incoming Sentri SOS texts that arrived with no mobile data"
                    setSound(alarmUri, attrs)
                    enableVibration(true)
                    vibrationPattern = pattern
                    lockscreenVisibility = NotificationCompat.VISIBILITY_PUBLIC
                    setShowBadge(false)
                },
            )
        }
        val open = PendingIntent.getActivity(
            app,
            INCOMING_SOS_NOTIF_ID,
            Intent(app, MainActivity::class.java)
                .putExtra("sentri_emergency", 1)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val n = NotificationCompat.Builder(app, INCOMING_SOS_CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_sentri)
            .setContentTitle("EMERGENCY — SOS received")
            .setContentText("From $from: $body")
            .setStyle(NotificationCompat.BigTextStyle().bigText("From $from: $body"))
            .setOngoing(true)
            .setAutoCancel(false)
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setCategory(NotificationCompat.CATEGORY_ALARM)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setSound(alarmUri)
            .setVibrate(pattern)
            .setContentIntent(open)
            .setFullScreenIntent(open, true)
            .build()
        nm.notify(INCOMING_SOS_NOTIF_ID, n)
    }

    private fun accessibilityEnabled(ctx: Context): Boolean {
        val enabled = Settings.Secure.getString(ctx.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES) ?: return false
        val cls = VolumeComboAccessibilityService::class.java.name
        val full = ComponentName(ctx.packageName, cls).flattenToString()
        val short = ComponentName(ctx.packageName, cls).flattenToShortString()
        return enabled.split(':').any { it.equals(full, true) || it.equals(short, true) }
    }

    private fun openSettings(ctx: Context, which: String) {
        // A missing settings screen on some OEM builds must not crash the app
        // through the channel: fall through to the always-present app details.
        try {
            ctx.startActivity(intentFor(which, ctx))
        } catch (t: Throwable) {
            try {
                ctx.startActivity(intentFor("app", ctx))
            } catch (t2: Throwable) {
                Log.e("Sentri", "openSettings failed", t2)
            }
        }
    }

    private fun intentFor(which: String, ctx: Context) = run {
        val i = when (which) {
            "overlay" -> Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:${ctx.packageName}"))
            "accessibility" -> Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)
            "battery" -> Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
            else -> Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${ctx.packageName}"))
        }
        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        i
    }

    /** Hands one emergency text to the carrier. No sent/delivery intents: true is acceptance only. */
    private fun sendEmergencySms(app: Context, phone: String, body: String): Boolean = try {
        if (app.checkSelfPermission(Manifest.permission.SEND_SMS) != PackageManager.PERMISSION_GRANTED) {
            Log.w("Sentri", "SEND_SMS not granted; offline emergency SMS could not be sent")
            false
        } else {
            val sms = if (Build.VERSION.SDK_INT >= 31) {
                app.getSystemService(SmsManager::class.java)
            } else {
                @Suppress("DEPRECATION") SmsManager.getDefault()
            }
            if (sms == null) {
                false
            } else {
                val parts = sms.divideMessage(body)
                sms.sendMultipartTextMessage(phone, null, parts, null, null)
                Log.i("Sentri", "emergency SMS accepted by carrier (${parts.size} part(s))")
                true
            }
        }
    } catch (t: Throwable) {
        Log.e("Sentri", "emergency SMS failed", t)
        false
    }

    /** Ongoing, loud, vibrating alarm notification — only for a real, post-window offline SOS. */
    private fun startLocalSiren(app: Context) {
        val nm = app.getSystemService(NotificationManager::class.java) ?: return
        val alarmUri = Settings.System.DEFAULT_ALARM_ALERT_URI
        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_ALARM)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()
        val pattern = longArrayOf(0, 500, 250, 500, 250)
        if (Build.VERSION.SDK_INT >= 26) {
            nm.createNotificationChannel(
                NotificationChannel(SIREN_CHANNEL, "Emergency siren", NotificationManager.IMPORTANCE_HIGH).apply {
                    description = "Loud local alarm for an emergency that could not reach the server"
                    setSound(alarmUri, attrs)
                    enableVibration(true)
                    vibrationPattern = pattern
                    lockscreenVisibility = NotificationCompat.VISIBILITY_PUBLIC
                    setShowBadge(false)
                },
            )
        }
        val open = PendingIntent.getActivity(
            app, 0, Intent(app, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val n = NotificationCompat.Builder(app, SIREN_CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_sentri)
            .setContentTitle("EMERGENCY SIREN")
            .setContentText("Sentri emergency is active. Call 112 if you can.")
            .setOngoing(true)
            .setAutoCancel(false)
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setCategory(NotificationCompat.CATEGORY_ALARM)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setSound(alarmUri)
            .setVibrate(pattern)
            .setContentIntent(open)
            .build()
        nm.notify(SIREN_NOTIF_ID, n)
    }

    /** A designed, Duolingo-style notification card that makes people want to open Sentri. */
    private fun showDesignedNotification(
        app: Context,
        title: String,
        body: String,
        tag: String,
        progress: Int,
        urgent: Boolean,
        badge: String = "🔥",
        level: String = "YOUR PROGRESS",
    ) {
        val nm = app.getSystemService(NotificationManager::class.java) ?: return
        val channelId = if (urgent) INCOMING_SOS_CHANNEL else "sentri_engagement"
        if (Build.VERSION.SDK_INT >= 26) {
            nm.createNotificationChannel(
                NotificationChannel(channelId, if (urgent) "Emergency alerts" else "Sentri updates", NotificationManager.IMPORTANCE_HIGH).apply {
                    description = "Sentri notifications with real progress and playful design"
                    enableVibration(true)
                    lockscreenVisibility = NotificationCompat.VISIBILITY_PUBLIC
                },
            )
        }
        val open = PendingIntent.getActivity(
            app,
            tag.hashCode(),
            Intent(app, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val views = RemoteViews(app.packageName, R.layout.notification_engagement)
        views.setTextViewText(R.id.nk_brand, if (urgent) "Sentri • Emergency" else "Sentri • Keep going!")
        views.setTextViewText(R.id.nk_badge, if (urgent) "🚨" else badge)
        views.setTextViewText(R.id.nk_title, title)
        views.setTextViewText(R.id.nk_body, body)
        views.setTextViewText(R.id.nk_level, level)
        views.setProgressBar(R.id.nk_progress, 100, progress.coerceIn(0, 100), false)
        views.setOnClickPendingIntent(R.id.nk_cta, open)

        val builder = NotificationCompat.Builder(app, channelId)
            .setSmallIcon(R.drawable.ic_stat_sentri)
            .setContentTitle(title)
            .setContentText(body)
            .setContentIntent(open)
            .setAutoCancel(true)
            .setCustomContentView(views)
            .setCustomBigContentView(views)
            .setPriority(if (urgent) NotificationCompat.PRIORITY_MAX else NotificationCompat.PRIORITY_HIGH)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
        nm.notify(tag.hashCode() and 0x7fffffff, builder.build())
    }

    private const val NUDGE_PREFS = "sentri_nudge_cache"
    private const val NUDGE_INTERVAL_MS = 6 * 60 * 60_000L

    /** Dart writes the latest real-data nudge whenever it syncs with the server. */
    private fun cacheNudge(app: Context, title: String, body: String, progress: Int, badge: String) {
        if (title.isEmpty() || body.isEmpty()) return
        app.getSharedPreferences(NUDGE_PREFS, Context.MODE_PRIVATE).edit()
            .putString("title", title)
            .putString("body", body)
            .putInt("progress", progress.coerceIn(0, 100))
            .putString("badge", badge)
            .putLong("cachedAt", System.currentTimeMillis())
            .apply()
    }

    /**
     * Fired by the 15-minute keep-alive alarm even when the app is closed.
     * Shows a Duolingo-style reminder from the last real server sync, at most
     * once every 6 hours and only during waking hours, and never with stale
     * data older than 24 hours.
     */
    fun maybeShowCachedNudge(app: Context) {
        val p = app.getSharedPreferences(NUDGE_PREFS, Context.MODE_PRIVATE)
        val title = p.getString("title", null) ?: return
        val body = p.getString("body", null) ?: return
        val now = System.currentTimeMillis()
        val cachedAt = p.getLong("cachedAt", 0L)
        if (cachedAt == 0L || now - cachedAt > 24 * 60 * 60_000L) return
        val lastShown = p.getLong("lastShown", 0L)
        if (now - lastShown < NUDGE_INTERVAL_MS) return
        val hour = java.util.Calendar.getInstance().get(java.util.Calendar.HOUR_OF_DAY)
        if (hour < 8 || hour > 21) return
        try {
            showDesignedNotification(
                app, title, body, "leaderboard",
                p.getInt("progress", 0), false,
                p.getString("badge", null) ?: "🔥",
                "YOUR PROGRESS",
            )
            p.edit().putLong("lastShown", now).apply()
        } catch (t: Throwable) {
            Log.e("Sentri", "cached nudge failed", t)
        }
    }

    private const val SIREN_CHANNEL = "sentri_siren"
    private const val SIREN_NOTIF_ID = 1003
    private const val INCOMING_SOS_CHANNEL = "sentri_incoming_sos"
    private const val INCOMING_SOS_NOTIF_ID = 1004
    private const val SOS_PREFS = "sentri_incoming_sos"
}
