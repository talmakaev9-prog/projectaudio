package host.suteki.projectaudio

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import com.yausername.ffmpeg.FFmpeg
import com.yausername.youtubedl_android.YoutubeDL
import com.yausername.youtubedl_android.YoutubeDLRequest
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.ThreadFactory

/**
 * Bridges the Dart `MediaDownloader` interface to youtubedl-android, which
 * bundles CPython + yt-dlp + ffmpeg. All yt-dlp arguments are built in Dart
 * (YouTube presets and the scdl-derived SoundCloud presets); this class only
 * runs them.
 *
 * Method channel `projectaudio/ytdlp`:
 *   init()                        -> null
 *   version()                     -> String?   bundled/updated yt-dlp version
 *   update()                      -> String?   "DONE" | "ALREADY_UP_TO_DATE"
 *   run({id, url, args})          -> {exitCode, out, err}
 *   cancel({id})                  -> Boolean
 * Event channel `projectaudio/ytdlp/progress`:
 *   {id, progress (0..100, -1 unknown), eta (s), line}
 *
 * Errors: "CANCELLED", "INIT_FAILED", "YTDLP_ERROR" (message = yt-dlp stderr).
 *
 * Threads: downloads run one at a time on their own background-priority
 * thread; quick calls (init, version, `-J` info lookups, ids starting with
 * "info-") use a separate pool, so a long download never queues them.
 * Progress lines are throttled to [PROGRESS_INTERVAL_MS] per run before they
 * are posted to the main thread: yt-dlp prints dozens per second, and each
 * one used to cost a main-thread post, a Dart event and a UI rebuild.
 */
class YtDlpPlugin private constructor(private val context: Context) :
    MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        private const val METHOD_CHANNEL = "projectaudio/ytdlp"
        private const val EVENT_CHANNEL = "projectaudio/ytdlp/progress"
        private const val PROGRESS_INTERVAL_MS = 300L

        private fun backgroundThreads(name: String) = ThreadFactory { r ->
            Thread({
                Process.setThreadPriority(Process.THREAD_PRIORITY_BACKGROUND)
                r.run()
            }, name)
        }

        @Volatile
        private var instance: YtDlpPlugin? = null

        /** Attaches (or re-attaches after activity re-creation) the channels. */
        fun attach(context: Context, messenger: BinaryMessenger) {
            val plugin = instance ?: synchronized(this) {
                instance ?: YtDlpPlugin(context.applicationContext).also { instance = it }
            }
            MethodChannel(messenger, METHOD_CHANNEL).setMethodCallHandler(plugin)
            EventChannel(messenger, EVENT_CHANNEL).setStreamHandler(plugin)
        }
    }

    /** Downloads: one at a time (the Dart queue is sequential too). */
    private val downloadExecutor: ExecutorService =
        Executors.newSingleThreadExecutor(backgroundThreads("ytdlp-download"))

    /** init / version / update / info lookups. */
    private val quickExecutor: ExecutorService =
        Executors.newFixedThreadPool(2, backgroundThreads("ytdlp-quick"))

    /** Run id → uptime of the last progress line sent to Dart. */
    private val lastProgressAt = ConcurrentHashMap<String, Long>()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val initLock = Any()

    @Volatile
    private var initialized = false

    @Volatile
    private var sink: EventChannel.EventSink? = null

    // ------------------------------------------------------------------ init

    /** Unpacks Python/yt-dlp/ffmpeg on first use (a few seconds, off main). */
    private fun ensureInit() {
        if (initialized) return
        synchronized(initLock) {
            if (initialized) return
            YoutubeDL.getInstance().init(context)
            FFmpeg.getInstance().init(context)
            initialized = true
        }
    }

    // ------------------------------------------------------------------ methods

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "init" -> runAsync(result) { ensureInit(); null }
            "version" -> runAsync(result) {
                ensureInit()
                YoutubeDL.getInstance().version(context)
            }
            "update" -> runAsync(result) {
                ensureInit()
                YoutubeDL.getInstance().updateYoutubeDL(context)?.toString()
            }
            "run" -> {
                val id = call.argument<String>("id")
                val url = call.argument<String>("url")
                val args = call.argument<List<String>>("args") ?: emptyList()
                if (id == null || url == null) {
                    result.error("BAD_ARGS", "id and url are required", null)
                    return
                }
                val pool = if (id.startsWith("info-")) quickExecutor else downloadExecutor
                runAsync(result, pool) { run(id, url, args) }
            }
            "cancel" -> {
                val id = call.argument<String>("id")
                if (id == null) {
                    result.success(false)
                } else {
                    result.success(YoutubeDL.getInstance().destroyProcessById(id))
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun run(id: String, url: String, args: List<String>): Map<String, Any?> {
        ensureInit()
        val request = YoutubeDLRequest(url)
        request.addCommands(args)
        val response = try {
            YoutubeDL.getInstance().execute(
                request,
                processId = id,
                callback = { progress: Float, eta: Long, line: String ->
                    if (shouldEmit(id, line)) {
                        emit(
                            mapOf(
                                "id" to id,
                                "progress" to progress.toDouble(),
                                "eta" to eta,
                                "line" to line,
                            )
                        )
                    }
                },
            )
        } finally {
            lastProgressAt.remove(id)
        }
        return mapOf(
            "exitCode" to response.exitCode,
            "out" to response.out,
            "err" to response.err,
        )
    }

    /**
     * Stage lines ("[ExtractAudio] Destination: …", "Downloading item 3 of
     * 9") always pass: the Dart side parses titles and counters from them.
     * Plain percentage lines pass at most every [PROGRESS_INTERVAL_MS].
     */
    private fun shouldEmit(id: String, line: String): Boolean {
        val isProgress = line.startsWith("[download]") && line.contains('%')
        if (!isProgress) return true
        val now = SystemClock.uptimeMillis()
        val last = lastProgressAt[id] ?: 0L
        val done = line.contains("100%") || line.contains("100.0%")
        if (!done && now - last < PROGRESS_INTERVAL_MS) return false
        lastProgressAt[id] = now
        return true
    }

    private fun runAsync(
        result: MethodChannel.Result,
        pool: ExecutorService = quickExecutor,
        block: () -> Any?,
    ) {
        pool.execute {
            try {
                val value = block()
                mainHandler.post { result.success(value) }
            } catch (e: YoutubeDL.CanceledException) {
                mainHandler.post { result.error("CANCELLED", "Download cancelled", null) }
            } catch (e: Throwable) {
                val code = if (initialized) "YTDLP_ERROR" else "INIT_FAILED"
                val message = e.message ?: e.javaClass.simpleName
                mainHandler.post { result.error(code, message, null) }
            }
        }
    }

    // ------------------------------------------------------------------ events

    private fun emit(event: Map<String, Any?>) {
        mainHandler.post { sink?.success(event) }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }
}
