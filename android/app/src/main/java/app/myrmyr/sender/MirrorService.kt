package app.myrmyr.sender

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.IBinder

/** Foreground service that owns the screen capture while mirroring is on. */
class MirrorService : Service() {
    private var session: StreamSession? = null
    private val stateListener: () -> Unit = { updateNotification() }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        MirrorState.addListener(stateListener)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                session?.stop(null) ?: stopSelf()
            }
            ACTION_START -> {
                // Android 14+ requires the foreground service to be running before the projection is created.
                startInForeground()
                val resultCode = intent.getIntExtra(EXTRA_RESULT_CODE, 0)
                val data: Intent? = if (Build.VERSION.SDK_INT >= 33) {
                    intent.getParcelableExtra(EXTRA_RESULT_DATA, Intent::class.java)
                } else {
                    @Suppress("DEPRECATION") intent.getParcelableExtra(EXTRA_RESULT_DATA)
                }
                val options = StreamOptions(
                    host = intent.getStringExtra(EXTRA_HOST) ?: "",
                    port = intent.getIntExtra(EXTRA_PORT, Protocol.DEFAULT_PORT),
                    pin = intent.getStringExtra(EXTRA_PIN) ?: "",
                    audio = intent.getBooleanExtra(EXTRA_AUDIO, true),
                    maxSize = intent.getIntExtra(EXTRA_MAX_SIZE, 1920),
                    bitrate = intent.getIntExtra(EXTRA_BITRATE, 8_000_000),
                    control = intent.getBooleanExtra(EXTRA_CONTROL, true),
                )
                val manager = getSystemService(MediaProjectionManager::class.java)!!
                val projection = if (data != null) manager.getMediaProjection(resultCode, data) else null
                if (projection == null) {
                    MirrorState.update(MirrorState.Status.ERROR, "Screen sharing permission was not granted")
                    stopSelf()
                    return START_NOT_STICKY
                }
                session?.stop(null)
                session = StreamSession(this, projection, options) {
                    session = null
                    stopSelf()
                }.also { it.start() }
            }
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        MirrorState.removeListener(stateListener)
        session?.stop(null)
        super.onDestroy()
    }

    private fun startInForeground() {
        val notification = buildNotification()
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun updateNotification() {
        if (session == null) return
        getSystemService(NotificationManager::class.java)!!.notify(NOTIFICATION_ID, buildNotification())
    }

    private fun buildNotification(): Notification {
        val manager = getSystemService(NotificationManager::class.java)!!
        if (manager.getNotificationChannel(CHANNEL_ID) == null) {
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "Mirroring", NotificationManager.IMPORTANCE_LOW)
            )
        }
        val open = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE,
        )
        val stop = PendingIntent.getService(
            this, 1, Intent(this, MirrorService::class.java).setAction(ACTION_STOP), PendingIntent.FLAG_IMMUTABLE,
        )
        return Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.presence_video_online)
            .setContentTitle("MyrMyr")
            .setContentText(MirrorState.message ?: "Mirroring your screen")
            .setContentIntent(open)
            .setOngoing(true)
            .addAction(Notification.Action.Builder(null, "Stop", stop).build())
            .build()
    }

    companion object {
        const val ACTION_START = "app.myrmyr.sender.START"
        const val ACTION_STOP = "app.myrmyr.sender.STOP"
        const val EXTRA_RESULT_CODE = "resultCode"
        const val EXTRA_RESULT_DATA = "resultData"
        const val EXTRA_HOST = "host"
        const val EXTRA_PORT = "port"
        const val EXTRA_PIN = "pin"
        const val EXTRA_AUDIO = "audio"
        const val EXTRA_MAX_SIZE = "maxSize"
        const val EXTRA_BITRATE = "bitrate"
        const val EXTRA_CONTROL = "control"
        private const val CHANNEL_ID = "mirroring"
        private const val NOTIFICATION_ID = 1

        fun stop(context: Context) {
            context.startService(Intent(context, MirrorService::class.java).setAction(ACTION_STOP))
        }
    }
}
