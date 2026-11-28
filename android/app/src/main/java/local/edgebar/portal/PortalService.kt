package local.edgebar.portal

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.os.Build
import android.os.IBinder
import android.os.Process
import androidx.core.app.NotificationCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

class PortalService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var stateJob: Job? = null
    private var transferNotifJob: Job? = null
    private var edgeJob: Job? = null
    private var overlay: DragPortalOverlayManager? = null
    private var previousExceptionHandler: Thread.UncaughtExceptionHandler? = null
    private var lastConnectionText: String = "Waiting for paired Mac…"

    private val screenReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == Intent.ACTION_SCREEN_OFF) {
                PortalLog.w("ACTION_SCREEN_OFF -> teardown overlay")
                overlay?.teardownPortal("screen_off")
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        installEmergencyExceptionHandler()
        createChannel()
        promoteForeground(lastConnectionText)

        runCatching {
            val filter = IntentFilter(Intent.ACTION_SCREEN_OFF)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(screenReceiver, filter, RECEIVER_NOT_EXPORTED)
            } else {
                registerReceiver(screenReceiver, filter)
            }
        }

        val manager = PortalConnectionManager.get(this)
        val mesh = PortalMeshCoordinator.get(this)
        val overlayManager = DragPortalOverlayManager(this, manager)
        this.overlay = overlayManager
        overlayManager.syncAttachment()

        edgeJob = scope.launch {
            manager.preferredEdge.collect { edge ->
                overlayManager.updateEdge(edge)
                overlayManager.syncAttachment()
            }
        }
        manager.startDiscoveryAndConnect()

        stateJob = scope.launch {
            manager.connectionState.collect { state ->
                overlayManager.updateConnected(state is ConnectionState.Connected)
                overlayManager.syncAttachment()
                lastConnectionText = when (state) {
                    is ConnectionState.Connected -> "Connected to ${state.host}:${state.port}"
                    is ConnectionState.Connecting -> "Connecting to Mac…"
                    is ConnectionState.WaitingMacApproval -> "Waiting for approval on Mac…"
                    is ConnectionState.Disconnected -> "Looking for Mac on Wi-Fi…"
                    is ConnectionState.Unpaired -> "Open SendWave to scan Mac QR"
                    is ConnectionState.Error -> state.message
                }
                if (!manager.transferState.value.active) {
                    updateNotification(lastConnectionText)
                }
            }
        }

        // Show ongoing transfer progress in notification after the overlay closes on commit.
        transferNotifJob = scope.launch {
            manager.transferState.collect { tf ->
                val text = when {
                    tf.active -> "Sending ${tf.fileName} (${tf.percent}%)…"
                    tf.error != null -> "Transfer error: ${tf.error}"
                    tf.done -> "Sent ${tf.fileName} to Mac"
                    else -> lastConnectionText
                }
                updateNotification(text, progress = if (tf.active) tf.percent else null)
            }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_RESET_PORTAL -> {
                PortalLog.w("reset portal requested from notification")
                overlay?.teardownPortal("notification_reset")
                updateNotification("Portal reset — ready")
                return START_STICKY
            }
            ACTION_PAUSE_RESUME -> {
                val nowPaused = !PortalMeshCoordinator.get(this).isPaused
                PortalMeshCoordinator.get(this).setPaused(nowPaused)
                updateNotification(if (nowPaused) "SendWave Paused" else lastConnectionText)
                return START_STICKY
            }
            ACTION_CANCEL_TRANSFER -> {
                overlay?.teardownPortal("notification_cancel")
                PortalMeshCoordinator.get(this).cancelActiveTransfers()
                updateNotification("Transfer cancelled")
                return START_STICKY
            }
            ACTION_SYNC_OVERLAY -> {
                overlay?.syncAttachment()
                return START_STICKY
            }
        }
        overlay?.syncAttachment()
        PortalConnectionManager.get(this).startDiscoveryAndConnect()
        return START_STICKY
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        PortalLog.w("onConfigurationChanged -> teardown & resync overlay")
        overlay?.teardownPortal("config_changed")
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        // Memory pressure is a hard exit path; a lost overlay is always preferable to a frozen phone.
        PortalLog.w("onTrimMemory($level) -> teardown overlay")
        overlay?.teardownPortal("trim_memory_$level")
    }

    override fun onDestroy() {
        runCatching { unregisterReceiver(screenReceiver) }
        overlay?.destroy()
        overlay = null
        edgeJob?.cancel()
        transferNotifJob?.cancel()
        stateJob?.cancel()
        scope.cancel()
        restoreEmergencyExceptionHandler()
        super.onDestroy()
    }

    private fun installEmergencyExceptionHandler() {
        previousExceptionHandler = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, throwable ->
            PortalLog.e("uncaught exception on ${thread.name}", throwable)
            DragPortalOverlayManager.activeInstance?.teardownPortalSync("uncaught_exception")
            val previous = previousExceptionHandler
            if (previous != null) previous.uncaughtException(thread, throwable)
            else Process.killProcess(Process.myPid())
        }
    }

    private fun restoreEmergencyExceptionHandler() {
        previousExceptionHandler?.let { Thread.setDefaultUncaughtExceptionHandler(it) }
        previousExceptionHandler = null
    }

    private fun promoteForeground(text: String) {
        val notification = buildNotification(text, progress = null)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun updateNotification(text: String, progress: Int? = null) {
        val nm = getSystemService(NotificationManager::class.java)
        nm?.notify(NOTIFICATION_ID, buildNotification(text, progress))
    }

    private fun buildNotification(text: String, progress: Int?): Notification {
        val tapIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val resetIntent = PendingIntent.getService(
            this,
            1,
            Intent(this, PortalService::class.java).apply { action = ACTION_RESET_PORTAL },
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val pauseIntent = PendingIntent.getService(
            this,
            2,
            Intent(this, PortalService::class.java).apply { action = ACTION_PAUSE_RESUME },
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val cancelIntent = PendingIntent.getService(
            this,
            3,
            Intent(this, PortalService::class.java).apply { action = ACTION_CANCEL_TRANSFER },
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val isPaused = runCatching { PortalMeshCoordinator.get(this).isPaused }.getOrDefault(false)
        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_upload_done)
            .setContentTitle("SendWave")
            .setContentText(text)
            .setContentIntent(tapIntent)
            .addAction(
                android.R.drawable.ic_media_pause,
                if (isPaused) "Resume" else "Pause",
                pauseIntent
            )
            .addAction(
                android.R.drawable.ic_menu_delete,
                "Cancel",
                cancelIntent
            )
            .addAction(
                android.R.drawable.ic_menu_close_clear_cancel,
                "Reset portal",
                resetIntent
            )
            .setOngoing(true)
            .setSilent(true)
        if (progress != null) {
            builder.setProgress(100, progress.coerceIn(0, 100), false)
        }
        return builder.build()
    }

    private fun createChannel() {
        val channel = NotificationChannel(
            CHANNEL_ID,
            "SendWave Connection",
            NotificationManager.IMPORTANCE_LOW
        )
        getSystemService(NotificationManager::class.java)?.createNotificationChannel(channel)
    }

    companion object {
        private const val CHANNEL_ID = "edgeportal_service"
        private const val NOTIFICATION_ID = 4201
        const val ACTION_RESET_PORTAL = "local.edgebar.portal.ACTION_RESET_PORTAL"
        const val ACTION_SYNC_OVERLAY = "local.edgebar.portal.ACTION_SYNC_OVERLAY"
        const val ACTION_PAUSE_RESUME = "local.edgebar.portal.ACTION_PAUSE_RESUME"
        const val ACTION_CANCEL_TRANSFER = "local.edgebar.portal.ACTION_CANCEL_TRANSFER"

        fun start(context: Context) {
            val intent = Intent(context, PortalService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }
    }
}
