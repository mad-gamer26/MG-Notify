package com.matthewdovi.mgnotify

import android.Manifest
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import org.json.JSONObject
import kotlin.random.Random

/**
 * Receives FCM pushes. Pushes with a notification are shown by the system
 * while the app is in the background; this service sees them only in the
 * foreground, and shows them itself then (iOS shows a banner in the foreground
 * too). Event pushes (signed_out, devices_updated, ...) are data-only and
 * always arrive here.
 */
class PushService : FirebaseMessagingService() {
    override fun onNewToken(token: String) {
        Handler(Looper.getMainLooper()).post { mgNotifyModel.updateDeviceToken(token) }
    }

    override fun onMessageReceived(message: RemoteMessage) {
        IncomingPush.handle(
            this,
            title = message.notification?.title ?: message.data["title"],
            body = message.notification?.body ?: message.data["message"],
            payloadText = message.data["mg_notify"],
        )
    }
}

/** What happens to a push that reaches the app, wherever it came from. */
object IncomingPush {
    fun handle(context: Context, title: String?, body: String?, payloadText: String?) {
        val payload = payloadText?.let { runCatching { JSONObject(it) }.getOrNull() }
        val isEvent = payload?.optString("event").orEmpty().isNotEmpty()
        val priority = payload?.optInt("priority", 0) ?: 0
        // Lowest priority is for the list only.
        if (!isEvent && priority > -2 && (title != null || body != null)) {
            val model = context.mgNotifyModel
            if (model.isInForeground && !model.isPendingTest(title.orEmpty())) {
                // The app is open: speak it and play its sound instead of showing it.
                Handler(Looper.getMainLooper()).post { model.announcePush(payload, title.orEmpty(), body.orEmpty()) }
            } else {
                show(context, title.orEmpty(), body.orEmpty(), payload, priority)
            }
        }
        Handler(Looper.getMainLooper()).post {
            val model = context.mgNotifyModel
            model.launch { model.receiveNotification(payload) }
        }
    }

    private fun show(context: Context, title: String, body: String, payload: JSONObject?, priority: Int) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            return
        }
        // The person's current sound choice decides, whatever channel the server named.
        val selectedSound = context.mgNotifyModel.selectedSound
        NotificationSounds.ensureChannels(context, selectedSound)
        val intent = Intent(context, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            .apply { payload?.let { putExtra(MainActivity.EXTRA_PUSH_PAYLOAD, it.toString()) } }
        val requestCode = Random.nextInt()
        val contentIntent = PendingIntent.getActivity(
            context,
            requestCode,
            intent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val model = context.mgNotifyModel
        val critical = priority >= 2 && model.criticalAlerts
        val channel = when {
            critical -> NotificationSounds.criticalChannelId(selectedSound)
            priority >= 1 -> NotificationSounds.timeSensitiveChannelId(selectedSound)
            priority < 0 -> NotificationSounds.LOW_CHANNEL_ID
            else -> NotificationSounds.channelIdForSound(selectedSound)
        }
        val notification = NotificationCompat.Builder(context, channel)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setPriority(
                when {
                    priority >= 1 -> NotificationCompat.PRIORITY_MAX
                    priority < 0 -> NotificationCompat.PRIORITY_LOW
                    else -> NotificationCompat.PRIORITY_HIGH
                },
            )
            .apply {
                // Do Not Disturb set to allow reminders lets these through too.
                if (priority >= 1 && !critical) setCategory(NotificationCompat.CATEGORY_REMINDER)
                if (critical) {
                    setCategory(NotificationCompat.CATEGORY_ALARM)
                    // Stop Alarm keeps the alert but silences it (opening or swiping it away does too).
                    val stop = PendingIntent.getBroadcast(
                        context, requestCode,
                        Intent(context, StopAlarmReceiver::class.java)
                            .putExtra(StopAlarmReceiver.EXTRA_ID, requestCode)
                            .putExtra(StopAlarmReceiver.EXTRA_TITLE, title)
                            .putExtra(StopAlarmReceiver.EXTRA_BODY, body)
                            .apply { payload?.let { putExtra(StopAlarmReceiver.EXTRA_PAYLOAD, it.toString()) } },
                        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
                    )
                    addAction(0, "Stop Alarm", stop)
                }
            }
            .setAutoCancel(true)
            .setContentIntent(contentIntent)
            .build()
        // A critical alert's sound repeats until it's stopped, opened or dismissed.
        if (critical) notification.flags = notification.flags or android.app.Notification.FLAG_INSISTENT
        NotificationManagerCompat.from(context).notify(requestCode, notification)
    }
}

/** Stop Alarm: shows the same alert again, quietly, which silences it. */
class StopAlarmReceiver : android.content.BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val id = intent.getIntExtra(EXTRA_ID, 0)
        val payload = intent.getStringExtra(EXTRA_PAYLOAD)
        val open = PendingIntent.getActivity(
            context, id,
            Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
                .apply { payload?.let { putExtra(MainActivity.EXTRA_PUSH_PAYLOAD, it) } },
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val body = intent.getStringExtra(EXTRA_BODY).orEmpty()
        val quiet = NotificationCompat.Builder(context, NotificationSounds.LOW_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(intent.getStringExtra(EXTRA_TITLE).orEmpty())
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setCategory(NotificationCompat.CATEGORY_ALARM)
            .setAutoCancel(true)
            .setContentIntent(open)
            .build()
        runCatching { NotificationManagerCompat.from(context).notify(id, quiet) }
    }

    companion object {
        const val EXTRA_ID = "id"
        const val EXTRA_TITLE = "title"
        const val EXTRA_BODY = "body"
        const val EXTRA_PAYLOAD = "payload"
    }
}
