package ng.sentri.sentri

import android.content.Context
import android.media.MediaRecorder
import android.os.Handler
import android.os.Looper
import java.io.File
import kotlin.math.log10

/**
 * v90: chat voice notes, on the ng.sentri/native channel — the channel every
 * Dart bridge call already uses. Earlier builds wired these into MainActivity's
 * water channel, which nothing calls, so recording silently never existed on
 * the phone. Telegram-grade clarity: AAC at 48 kHz and 128 kbps in an m4a.
 */
object VoiceNotes {
    private var recorder: MediaRecorder? = null
    private var path: String? = null
    private val meterHandler = Handler(Looper.getMainLooper())
    private var meterTick: Runnable? = null

    /// Normalised live microphone level (0..1) from MediaRecorder.maxAmplitude,
    /// sampled every 80 ms while recording. Drives the frequency bars in chat.
    @Volatile private var liveLevel: Double = 0.0
    fun level(): Double = liveLevel

    private fun startMeter(r: MediaRecorder) {
        val tick = object : Runnable {
            override fun run() {
                if (recorder !== r) return
                liveLevel = try {
                    val amp = r.maxAmplitude
                    if (amp <= 0) 0.0
                    else ((20.0 * log10(amp / 32767.0) + 55.0) / 55.0).coerceIn(0.0, 1.0)
                } catch (_: Throwable) {
                    0.0
                }
                meterHandler.postDelayed(this, 80)
            }
        }
        meterTick = tick
        meterHandler.post(tick)
    }

    private fun stopMeter() {
        meterTick?.let { meterHandler.removeCallbacks(it) }
        meterTick = null
        liveLevel = 0.0
    }

    /** Starts a recording; returns the file's path, or null when it cannot start. */
    @Synchronized
    fun start(app: Context): String? {
        if (recorder != null) return null // one recording at a time
        val f = File(app.cacheDir, "sentri-voice-${System.currentTimeMillis()}.m4a")
        val r = if (android.os.Build.VERSION.SDK_INT >= 31) {
            MediaRecorder(app)
        } else {
            @Suppress("DEPRECATION") MediaRecorder()
        }
        try {
            r.setAudioSource(MediaRecorder.AudioSource.MIC)
            r.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
            r.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
            r.setAudioSamplingRate(48000)
            r.setAudioEncodingBitRate(128_000)
            r.setAudioChannels(1)
            // A runaway recording would make the base64 upload impossible.
            r.setMaxDuration(300_000)
            r.setOutputFile(f.absolutePath)
            r.prepare()
            r.start()
        } catch (t: Throwable) {
            android.util.Log.e("Sentri", "voice start failed", t)
            try { r.release() } catch (_: Throwable) {}
            f.delete()
            return null
        }
        recorder = r
        path = f.absolutePath
        startMeter(r)
        return f.absolutePath
    }

    /** Stops and returns the finished file's path, or null when the take is unusable. */
    @Synchronized
    fun stop(): String? {
        val p = path
        val r = recorder
        recorder = null
        path = null
        stopMeter()
        if (r == null || p == null) return null
        return try {
            r.stop()
            // A recording that never captured audio is not a voice note. Report
            // it honestly instead of sending an empty m4a the other phone
            // cannot play (the old "0:00" bubble).
            if (File(p).length() < 1024) {
                File(p).delete()
                null
            } else {
                p
            }
        } catch (_: Throwable) {
            File(p).delete()
            null
        } finally {
            try { r.release() } catch (_: Throwable) {}
        }
    }
}
