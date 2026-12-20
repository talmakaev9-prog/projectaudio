package host.suteki.projectaudio

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * `projectaudio/media`: audio files Android's media index (MediaStore) knows
 * about, on every volume, including SD cards and USB drives.
 *
 * Why: walking an SD card with plain file listing is unreliable on Android
 * 11+ (scoped storage). Some phones refuse to list the card's folders to an
 * app that only has READ_MEDIA_AUDIO, and the walk also trips over the
 * protected `Android/` folder. MediaStore is how the system itself sees the
 * card, so the scanner asks it for the file paths and then reads tags from
 * the files as usual.
 *
 *   audioFiles() → List<String> absolute paths (ringtones, alarms and
 *                  notification sounds excluded). Empty without permission.
 */
object MediaIndexPlugin {
    private val executor = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    fun attach(context: Context, messenger: BinaryMessenger) {
        val app = context.applicationContext
        MethodChannel(messenger, "projectaudio/media").setMethodCallHandler { call, result ->
            when (call.method) {
                "audioFiles" -> executor.execute {
                    val paths = try {
                        audioFiles(app)
                    } catch (_: SecurityException) {
                        emptyList() // no audio permission yet
                    } catch (_: Exception) {
                        emptyList()
                    }
                    main.post { result.success(paths) }
                }
                else -> result.notImplemented()
            }
        }
    }

    @Suppress("DEPRECATION") // DATA is the only way to get a file path
    private fun audioFiles(context: Context): List<String> {
        val volumes = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            MediaStore.getExternalVolumeNames(context).toList()
        } else {
            listOf("external")
        }
        val projection = arrayOf(MediaStore.Audio.Media.DATA)
        val selection = "${MediaStore.Audio.Media.IS_RINGTONE} = 0 AND " +
            "${MediaStore.Audio.Media.IS_ALARM} = 0 AND " +
            "${MediaStore.Audio.Media.IS_NOTIFICATION} = 0"
        val out = LinkedHashSet<String>()
        for (volume in volumes) {
            val uri = MediaStore.Audio.Media.getContentUri(volume)
            context.contentResolver.query(uri, projection, selection, null, null)?.use { c ->
                val col = c.getColumnIndexOrThrow(MediaStore.Audio.Media.DATA)
                while (c.moveToNext()) {
                    c.getString(col)?.takeIf { it.isNotEmpty() }?.let(out::add)
                }
            }
        }
        return out.toList()
    }
}
