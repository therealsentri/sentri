package ng.sentri.sentri

import android.content.Context

/** Trigger settings shared between the Flutter app and the always-on native services. */
object Prefs {
    private const val FILE = "sentri_native"

    data class Triggers(
        val enabled: Boolean,
        val shake: Boolean,
        val volume: Boolean,
        val power: Boolean,
        val floating: Boolean,
        val shakeSensitivity: Double,
        val powerPresses: Int = 4,
    )

    fun save(ctx: Context, t: Triggers) {
        ctx.getSharedPreferences(FILE, Context.MODE_PRIVATE).edit()
            .putBoolean("enabled", t.enabled)
            .putBoolean("shake", t.shake)
            .putBoolean("volume", t.volume)
            .putBoolean("power", t.power)
            .putBoolean("floating", t.floating)
            .putFloat("sens", t.shakeSensitivity.toFloat())
            .putInt("presses", t.powerPresses.coerceIn(3, 6))
            .apply()
    }

    fun load(ctx: Context): Triggers {
        val p = ctx.getSharedPreferences(FILE, Context.MODE_PRIVATE)
        // v90p: one-time migration - the old default had shake on, and it fired
        // emergencies by itself. Every phone gets shake switched off once; it
        // can be re-enabled (now much harder to fire) in settings.
        if (!p.getBoolean("v90p_migrated", false)) {
            p.edit().putBoolean("shake", false).putBoolean("v90p_migrated", true).apply()
        }
        return Triggers(
            enabled = p.getBoolean("enabled", false),
            shake = p.getBoolean("shake", false),
            volume = p.getBoolean("volume", true),
            power = p.getBoolean("power", false),
            floating = p.getBoolean("floating", true),
            shakeSensitivity = p.getFloat("sens", 1.0f).toDouble(),
            powerPresses = p.getInt("presses", 4).coerceIn(3, 6),
        )
    }
}
