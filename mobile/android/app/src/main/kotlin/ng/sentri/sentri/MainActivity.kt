package ng.sentri.sentri

import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * The screen. It attaches to the shared engine from [SentriEngine], so an alert that was started by a
 * gesture while the phone slept is already running when this opens. Shows over the lock screen so the
 * cancel-PIN screen is visible when an alert starts from a locked phone.
 *
 * It extends [FlutterFragmentActivity] (not the plain FlutterActivity) on purpose: the Health tab's
 * permission requests go through Android's registerForActivityResult, which only exists on
 * ComponentActivity - and FragmentActivity is that. Everything else behaves identically.
 *
 * v43: hosts the ng.sentri/water MethodChannel - the Dart side's way into the NATIVE
 * drink-water alarm chain in [WaterReminderReceiver]. The plugin-based chain of pre-laid
 * one-shot notifications was being pruned to its first link by some phones' power
 * managers (Transsion XOS / HiOS in particular): one reminder arrived, then silence.
 * A receiver the system itself wakes, which re-arms the next alarm before returning,
 * cannot be pruned that way. The channel is registered in [configureFlutterEngine],
 * which runs for the shared engine on every screen open; setting the handler again
 * simply replaces the previous one, so re-entry is safe.
 */
class MainActivity : FlutterFragmentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        } else {
            @Suppress("DEPRECATION")
            window.addFlags(
                WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON,
            )
        }
    }

    // The shared engine is normally the one the always-on service pre-warmed. If
    // building it fails (a broken engine, an OOM moment), a fresh one is better
    // than a dead screen: let Flutter create its own.
    override fun provideFlutterEngine(context: android.content.Context): FlutterEngine? = try {
        SentriEngine.get(context)
    } catch (t: Throwable) {
        android.util.Log.e("Sentri", "shared engine failed, falling back", t)
        null
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // v46: every screen open renews the standing trigger keep-alive alarm, so the
        // emergency gestures survive long stretches without the app being opened.
        AlertKeepalive.arm(applicationContext)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ng.sentri/water")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "schedule" -> {
                        val minutes = call.argument<Int>("minutes") ?: 0
                        val title = call.argument<String>("title") ?: ""
                        val body = call.argument<String>("body") ?: ""
                        if (minutes <= 0) {
                            result.error("bad_args", "minutes must be positive", null)
                        } else {
                            WaterReminderReceiver.start(applicationContext, minutes, title, body)
                            result.success(null)
                        }
                    }
                    "cancel" -> {
                        WaterReminderReceiver.stop(applicationContext)
                        result.success(null)
                    }
                    "status" -> result.success(WaterReminderReceiver.status(applicationContext))
                    // The native crash notebook: the newest uncaught Java/Kotlin stack,
                    // handed to Dart so the app can offer to share it. Read-and-clear,
                    // like the Dart-side crash log.
                    "lastNativeCrash" -> result.success(CrashGuardApp.read(applicationContext, clear = call.argument<Boolean>("clear") == true))
                    // The offline SOS rail: text the emergency contacts through
                    // the mobile network itself, no internet involved. Returns
                    // how many numbers the SMS actually left this phone.
                    "sendSms" -> {
                        val numbers = (call.argument<List<String>>("numbers") ?: emptyList()).filter { it.isNotBlank() }.distinct()
                        val body = call.argument<String>("body") ?: ""
                        result.success(if (numbers.isEmpty() || body.isEmpty()) 0 else runCatching { sendSmsAll(numbers, body) }.getOrDefault(0))
                    }
                    // Why the process died last time — this is the one record that
                    // survives even a SIGNAL crash (SIGSEGV/SIGABRT in native code),
                    // which no uncaught-exception handler can ever see.
                    "exitInfo" -> {
                        val info: List<Map<String, Any>> = try { exitInfoReport(applicationContext) } catch (_: Throwable) { emptyList() }
                        result.success(info)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /** The engine outlives the screen: it keeps the alert and the location share running. */
    override fun shouldDestroyEngineWithHost(): Boolean = false

    /** Sends [body] to every number, splitting long texts as the network prefers. */
    private fun sendSmsAll(numbers: List<String>, body: String): Int {
        val sm = if (Build.VERSION.SDK_INT >= 31) {
            applicationContext.getSystemService(android.telephony.SmsManager::class.java)
        } else {
            @Suppress("DEPRECATION") android.telephony.SmsManager.getDefault()
        } ?: return 0
        val parts = sm.divideMessage(body)
        var sent = 0
        for (n in numbers) {
            try {
                sm.sendMultipartTextMessage(n, null, parts, null, null)
                sent++
            } catch (t: Throwable) {
                android.util.Log.e("Sentri", "sms to $n failed", t)
            }
        }
        return sent
    }

    /** The last few process exits, newest first, as readable maps for Dart. */
    private fun exitInfoReport(ctx: android.content.Context): List<Map<String, Any>> {
        if (Build.VERSION.SDK_INT < 31) return emptyList()
        val am = ctx.getSystemService(android.app.ActivityManager::class.java) ?: return emptyList()
        val out = mutableListOf<Map<String, Any>>()
        try {
            for (r in am.getHistoricalProcessExitReasons(ctx.packageName, 0, 8)) {
                out.add(
                    mapOf(
                        "timestamp" to r.timestamp,
                        "reason" to r.reason,
                        "description" to (r.description ?: ""),
                    ),
                )
            }
        } catch (_: Throwable) {
        }
        return out
    }
}
