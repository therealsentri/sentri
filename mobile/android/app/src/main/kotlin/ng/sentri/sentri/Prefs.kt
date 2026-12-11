package ng.sentri.sentri

import android.content.Context

/** Trigger settings shared between the Flutter app and the always-on native services. */
object Prefs {
    private const val FILE = "sentri_native"

    data class Triggers(
        val enabled: Boolean,
        val volume: Boolean,
        val power: Boolean,
        val floating: Boolean,
        val powerPresses: Int = 4,
    )

    fun save(ctx: Context, t: Triggers) {
        ctx.getSharedPreferences(FILE, Context.MODE_PRIVATE).edit()
            .putBoolean("enabled", t.enabled)
            .putBoolean("volume", t.volume)
            .putBoolean("power", t.power)
            .putBoolean("floating", t.floating)
            .putInt("presses", t.powerPresses.coerceIn(3, 6))
            .apply()
    }

    fun load(ctx: Context): Triggers {
        val p = ctx.getSharedPreferences(FILE, Context.MODE_PRIVATE)
        return Triggers(
            enabled = p.getBoolean("enabled", false),
            volume = p.getBoolean("volume", true),
            power = p.getBoolean("power", false),
            floating = p.getBoolean("floating", true),
            powerPresses = p.getInt("presses", 4).coerceIn(3, 6),
        )
    }
}
