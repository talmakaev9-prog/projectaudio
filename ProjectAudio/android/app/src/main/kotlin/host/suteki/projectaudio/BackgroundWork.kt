package host.suteki.projectaudio

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Keeps long YouTube / SoundCloud downloads and radio recordings alive when
 * the app is in the background: a foreground service (type dataSync) with
 * a progress notification, plus a partial wake lock and a Wi-Fi lock.
 *
 * Method channel `projectaudio/background`:
 *   update({title, text, progress})  starts the service or updates it
 *                                    (progress 0..100, -1 = indeterminate)
 *   stop()                           stops it
 *   isIgnoringBatteryOptimizations() -> Boolean
 *   requestIgnoreBatteryOptimizations() -> opens the system dialog
 *   openBatterySettings()            -> battery-optimization list (fallback,
 *                                       also useful on Samsung/Xiaomi/…)
 */
class BackgroundWorkService : Service() {

    companion object {
        private const val CHANNEL_ID = "host.suteki.projectaudio.background"
        private const val NOTIFICATION_ID = 4711
        private const val ACTION_UPDATE = "update"
        private const val ACTION_STOP = "stop"

        @Volatile
        private var instance: BackgroundWorkService? = null

        val running: Boolean get() = instance != null

        /** stop() arrived while the service was still starting. */
        @Volatile
        private var pendingStop = false

        fun update(context: Context, title: String, text: String, progress: Int) {
            pendingStop = false
            // Already in the foreground: just refresh the notification (no
            // new service start, which Android limits from the background).
            instance?.let {
                it.refresh(title, text, progress)
                return
            }
            val intent = Intent(context, BackgroundWorkService::class.java)
                .setAction(ACTION_UPDATE)
                .putExtra("title", title)
                .putExtra("text", text)
                .putExtra("progress", progress)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(@Suppress("UNUSED_PARAMETER") context: Context) {
            val service = instance
            if (service == null) pendingStop = true else service.shutdown()
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            shutdown()
            return START_NOT_STICKY
        }
        val notification = build(
            intent?.getStringExtra("title") ?: "ProjectAudio",
            intent?.getStringExtra("text") ?: "",
            intent?.getIntExtra("progress", -1) ?: -1,
        )
        if (instance == null) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            instance = this
            acquireLocks()
            if (pendingStop) {
                pendingStop = false
                shutdown()
            }
        } else {
            getSystemService(NotificationManager::class.java)
                ?.notify(NOTIFICATION_ID, notification)
        }
        return START_NOT_STICKY
    }

    fun refresh(title: String, text: String, progress: Int) {
        getSystemService(NotificationManager::class.java)
            ?.notify(NOTIFICATION_ID, build(title, text, progress))
    }

    /** Android 15+: dataSync services get ~6 h per day; stop cleanly. */
    override fun onTimeout(startId: Int, fgsType: Int) {
        shutdown()
    }

    override fun onDestroy() {
        releaseLocks()
        if (instance === this) instance = null
        super.onDestroy()
    }

    fun shutdown() {
        releaseLocks()
        if (instance === this) instance = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        stopSelf()
    }

    @SuppressLint("WakelockTimeout")
    private fun acquireLocks() {
        if (wakeLock == null) {
            wakeLock = getSystemService(PowerManager::class.java)
                ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "ProjectAudio:background")
                ?.apply { setReferenceCounted(false); acquire() }
        }
        if (wifiLock == null) {
            @Suppress("DEPRECATION")
            wifiLock = (applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager)
                ?.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "ProjectAudio:background")
                ?.apply { setReferenceCounted(false); acquire() }
        }
    }

    private fun releaseLocks() {
        try { wakeLock?.takeIf { it.isHeld }?.release() } catch (e: Throwable) {}
        try { wifiLock?.takeIf { it.isHeld }?.release() } catch (e: Throwable) {}
        wakeLock = null
        wifiLock = null
    }

    private fun build(title: String, text: String, progress: Int): Notification {
        val manager = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            manager?.getNotificationChannel(CHANNEL_ID) == null
        ) {
            manager?.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    "Downloads & recordings",
                    NotificationManager.IMPORTANCE_LOW,
                ).apply { description = "Progress of downloads and radio recordings" }
            )
        }
        val open = packageManager.getLaunchIntentForPackage(packageName)?.let {
            PendingIntent.getActivity(
                this, 0, it,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        builder
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(title)
            .setContentText(text)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(open)
            .setStyle(Notification.BigTextStyle().bigText(text))
        if (progress in 0..100) {
            builder.setProgress(100, progress, false)
        } else {
            builder.setProgress(0, 0, true)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        return builder.build()
    }
}

/** Dart bridge for [BackgroundWorkService] and battery-optimization settings. */
object BackgroundWorkPlugin {
    fun attach(context: Context, messenger: BinaryMessenger) {
        val app = context.applicationContext
        MethodChannel(messenger, "projectaudio/background").setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "update" -> {
                        BackgroundWorkService.update(
                            app,
                            call.argument<String>("title") ?: "ProjectAudio",
                            call.argument<String>("text") ?: "",
                            call.argument<Int>("progress") ?: -1,
                        )
                        result.success(null)
                    }
                    "stop" -> {
                        BackgroundWorkService.stop(app)
                        result.success(null)
                    }
                    "isIgnoringBatteryOptimizations" -> {
                        val pm = app.getSystemService(PowerManager::class.java)
                        result.success(
                            Build.VERSION.SDK_INT < Build.VERSION_CODES.M ||
                                pm?.isIgnoringBatteryOptimizations(app.packageName) == true
                        )
                    }
                    "requestIgnoreBatteryOptimizations" -> {
                        @SuppressLint("BatteryLife")
                        val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
                            .setData(Uri.parse("package:${app.packageName}"))
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        try {
                            context.startActivity(intent)
                        } catch (e: Throwable) {
                            context.startActivity(
                                Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            )
                        }
                        result.success(null)
                    }
                    "openBatterySettings" -> {
                        context.startActivity(
                            Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        )
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (e: Throwable) {
                result.error("BACKGROUND_ERROR", e.message ?: e.javaClass.simpleName, null)
            }
        }
    }
}
