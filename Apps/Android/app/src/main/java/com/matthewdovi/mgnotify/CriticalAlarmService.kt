package com.matthewdovi.mgnotify

import android.app.Notification
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/**
 * Sounds a critical alert's alarm. Android pauses a background app soon
 * after it posts a notification, so the alarm plays from a short foreground
 * service whose notification is the critical alert itself (with Stop Alarm).
 * It stops on Stop Alarm, opening or dismissing the alert, or after
 * [NotificationSounds.CRITICAL_MAX_MS]; the alert stays in the shade.
 */
class CriticalAlarmService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notification = intent?.let {
            if (Build.VERSION.SDK_INT >= 33) it.getParcelableExtra(EXTRA_NOTIFICATION, Notification::class.java)
            else @Suppress("DEPRECATION") it.getParcelableExtra(EXTRA_NOTIFICATION)
        }
        val id = intent?.getIntExtra(EXTRA_ID, 0) ?: 0
        if (notification == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        ServiceCompat.startForeground(this, id, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
        NotificationSounds.playCritical(
            this,
            intent.getStringExtra(EXTRA_SOUND).orEmpty(),
            intent.getFloatExtra(EXTRA_VOLUME, 1f),
            repeat = true,
        ) { finish() }
        return START_NOT_STICKY
    }

    private fun finish() {
        // The alert stays in the shade; only the alarm ends.
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_DETACH)
        stopSelf()
    }

    override fun onDestroy() {
        NotificationSounds.stopCritical()
        super.onDestroy()
    }

    companion object {
        private const val EXTRA_NOTIFICATION = "notification"
        private const val EXTRA_ID = "id"
        private const val EXTRA_SOUND = "sound"
        private const val EXTRA_VOLUME = "volume"

        /** Posts [notification] and sounds its alarm; plays directly if the service can't start. */
        fun start(context: Context, id: Int, notification: Notification, sound: String, volume: Float) {
            val intent = Intent(context, CriticalAlarmService::class.java)
                .putExtra(EXTRA_NOTIFICATION, notification)
                .putExtra(EXTRA_ID, id)
                .putExtra(EXTRA_SOUND, sound)
                .putExtra(EXTRA_VOLUME, volume)
            try {
                ContextCompat.startForegroundService(context, intent)
            } catch (e: Exception) {
                Log.w("MGNotify", "Couldn't start the alarm service; playing directly", e)
                NotificationSounds.playCritical(context, sound, volume, repeat = true)
            }
        }

        fun stop(context: Context) {
            NotificationSounds.stopCritical()
            context.stopService(Intent(context, CriticalAlarmService::class.java))
        }
    }
}
