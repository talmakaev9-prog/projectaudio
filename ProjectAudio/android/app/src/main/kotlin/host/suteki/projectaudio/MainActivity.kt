package host.suteki.projectaudio

import android.content.Intent
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * AudioServiceActivity (not FlutterActivity) so the audio_service media
 * session shares this activity's Flutter engine.
 *
 * Also hosts:
 *  - the yt-dlp channel ([YtDlpPlugin]);
 *  - background work / battery settings ([BackgroundWorkPlugin]);
 *  - the MediaStore audio index for SD-card scanning ([MediaIndexPlugin]);
 *  - `projectaudio/share`: text shared to the app (YouTube/SoundCloud links).
 *    Dart pulls a cold-start share with `takeSharedText` and receives later
 *    ones through `sharedText`.
 */
class MainActivity : AudioServiceActivity() {
    private var shareChannel: MethodChannel? = null
    private var pendingSharedText: String? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        YtDlpPlugin.attach(this, messenger)
        BackgroundWorkPlugin.attach(this, messenger)
        MediaIndexPlugin.attach(this, messenger)

        shareChannel = MethodChannel(messenger, "projectaudio/share").also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method == "takeSharedText") {
                    result.success(pendingSharedText)
                    pendingSharedText = null
                } else {
                    result.notImplemented()
                }
            }
        }
        sharedText(intent)?.let { pendingSharedText = it }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val text = sharedText(intent) ?: return
        val channel = shareChannel
        if (channel == null) {
            pendingSharedText = text
        } else {
            channel.invokeMethod("sharedText", text)
        }
    }

    private fun sharedText(intent: Intent?): String? {
        if (intent?.action != Intent.ACTION_SEND) return null
        if (intent.type?.startsWith("text/") != true) return null
        return intent.getStringExtra(Intent.EXTRA_TEXT)?.takeIf { it.isNotBlank() }
    }
}
