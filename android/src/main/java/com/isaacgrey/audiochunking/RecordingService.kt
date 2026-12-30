package com.isaacgrey.audiochunking

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import androidx.core.app.NotificationCompat

// Keeps the microphone working while the app is in the background or the phone is locked, and
// shows the notification Android requires for that. Its Stop button works from the lock screen.
//
// Call the companion functions from the main thread only.
class RecordingService : Service() {
    enum class State(val title: String) {
        RECORDING("Sidekick is recording"),
        PAUSED("Sidekick is paused"),
        // Recording has ended, but JS still has to save and upload the last chunk.
        SAVING("Saving your recording")
    }

    companion object {
        private const val NOTIFICATION_ID = 7301
        private const val CHANNEL_ID = "sidekick_recording"
        private const val ACTION_START = "com.isaacgrey.audiochunking.START"
        private const val ACTION_STOP = "com.isaacgrey.audiochunking.STOP"
        // In case JS never calls hideRecordingNotification().
        private const val MAX_SAVING_MS = 60_000L

        private var instance: RecordingService? = null
        private var onStarted: ((Exception?) -> Unit)? = null
        private var onStopPressed: (() -> Unit)? = null

        // Calls onStarted with null once the microphone is safe to open, or with what went wrong.
        // Uses startService, not startForegroundService: recording can only start while the app is
        // open, and startForegroundService crashes the app if Android then refuses the service.
        fun start(context: Context, onStopPressed: () -> Unit, onStarted: (Exception?) -> Unit) {
            instance?.cancelSaving()
            this.onStopPressed = onStopPressed
            this.onStarted = onStarted
            try {
                val intent = Intent(context, RecordingService::class.java).setAction(ACTION_START)
                checkNotNull(context.startService(intent)) { "RecordingService not found" }
            } catch (e: Exception) {
                reportStarted(e)
            }
        }

        fun show(state: State) {
            instance?.update(state)
        }

        fun stop() {
            instance?.finish()
        }

        private fun reportStarted(error: Exception?) {
            val callback = onStarted
            onStarted = null
            callback?.invoke(error)
        }
    }

    private val handler = Handler(Looper.getMainLooper())
    private val savingTimeout = Runnable { finish() }
    private var savingWakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START -> {
                try {
                    startInForeground()
                    instance = this
                    reportStarted(null)
                } catch (e: Exception) {
                    stopSelf()
                    reportStarted(e)
                }
            }
            // A press can land just as the service ends; there's nothing left to stop then.
            ACTION_STOP -> if (instance === this) onStopPressed?.invoke() else stopSelf()
            else -> stopSelf()
        }
        // A restarted service couldn't resume the recording.
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        cancelSaving()
        if (instance === this) instance = null
        super.onDestroy()
    }

    private fun startInForeground() {
        createChannel()
        val notification = buildNotification(State.RECORDING)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    // Uses notify() rather than startForeground(), which Android 14+ refuses for a microphone
    // service while the app is in the background.
    private fun update(state: State) {
        if (state == State.SAVING) beginSaving() else cancelSaving()
        notificationManager().notify(NOTIFICATION_ID, buildNotification(state))
    }

    private fun finish() {
        cancelSaving()
        instance = null
        @Suppress("DEPRECATION")
        stopForeground(true)
        stopSelf()
    }

    // Recording is what kept a locked phone awake, so hold it awake while JS saves the last chunk.
    private fun beginSaving() {
        if (savingWakeLock != null) return
        val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
        savingWakeLock = powerManager
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Sidekick:SavingRecording")
            .apply { acquire(MAX_SAVING_MS) }
        handler.postDelayed(savingTimeout, MAX_SAVING_MS)
    }

    private fun cancelSaving() {
        handler.removeCallbacks(savingTimeout)
        savingWakeLock?.let { if (it.isHeld) it.release() }
        savingWakeLock = null
    }

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        // Default importance but no sound: phones can hide low-importance ("silent")
        // notifications on the lock screen.
        val channel = NotificationChannel(CHANNEL_ID, "Recording", NotificationManager.IMPORTANCE_DEFAULT).apply {
            description = "Shown while Sidekick is recording"
            lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            setSound(null, null)
            enableVibration(false)
            setShowBadge(false)
        }
        notificationManager().createNotificationChannel(channel)
    }

    private fun buildNotification(state: State): Notification {
        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_sidekick_recording)
            .setContentTitle(state.title)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setContentIntent(openAppIntent())
        if (state != State.SAVING) builder.addAction(0, "Stop", stopIntent())
        return builder.build()
    }

    // Goes to this service rather than an activity: Android makes the user unlock the phone before
    // a notification button can open an activity.
    private fun stopIntent(): PendingIntent {
        val intent = Intent(this, RecordingService::class.java).setAction(ACTION_STOP)
        return PendingIntent.getService(this, 0, intent, pendingIntentFlags())
    }

    private fun openAppIntent(): PendingIntent? {
        val intent = packageManager.getLaunchIntentForPackage(packageName) ?: return null
        return PendingIntent.getActivity(this, 0, intent, pendingIntentFlags())
    }

    private fun pendingIntentFlags(): Int {
        val immutable = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0
        return PendingIntent.FLAG_UPDATE_CURRENT or immutable
    }

    private fun notificationManager() =
        getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
}
