package ng.sentri.sentri

import android.app.Application
import android.content.Context
import java.io.File
import java.io.PrintWriter
import java.io.StringWriter

/**
 * Catches the crashes Dart can never see: an uncaught exception on any Java/Kotlin
 * thread (a receiver, the service, the accessibility service) would normally kill
 * the process and leave "Sentri keeps stopping" with no trace on the phone. This
 * writes the stack to a small file first, then hands over to the system handler so
 * the crash is still reported the usual way.
 *
 * The Dart side reads the file through the native channel (lastNativeCrash) and
 * offers to share the report — so the next crash tells us exactly where it was.
 */
class CrashGuardApp : Application() {

    override fun onCreate() {
        super.onCreate()
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, throwable ->
            try {
                val sw = StringWriter()
                throwable.printStackTrace(PrintWriter(sw))
                val report = buildString {
                    append("=== Sentri native crash ")
                    append(System.currentTimeMillis())
                    append(" on ")
                    append(thread.name)
                    append("\n")
                    append(sw.toString())
                }
                val f = File(filesDir, FILE_NAME)
                synchronized(CrashGuardApp::class.java) {
                    // Keep the newest report and trim an old big one: the file must
                    // never grow unbounded on a looping crash.
                    val text = if (f.exists()) f.readText() else ""
                    val joined = report + (if (text.length < 64_000) "\n" + text else "")
                    f.writeText(joined.take(96_000))
                }
            } catch (_: Throwable) {
                // Writing the report must never replace the crash itself.
            }
            previous?.uncaughtException(thread, throwable)
        }
    }

    companion object {
        const val FILE_NAME = "last_native_crash.txt"

        /** The newest report, or null. [clear] wipes it so it is only offered once. */
        fun read(context: Context, clear: Boolean): String? {
            return try {
                val f = File(context.filesDir, FILE_NAME)
                if (!f.exists()) return null
                val text = f.readText().trim()
                if (clear) f.delete()
                if (text.isEmpty()) null else text
            } catch (_: Throwable) {
                null
            }
        }
    }
}
