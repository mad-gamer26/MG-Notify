package com.matthewdovi.mgnotify

import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.provider.Settings
import androidx.core.content.FileProvider
import java.io.File
import java.security.MessageDigest

/**
 * Notification sounds on Android live in notification channels, and a
 * channel's sound can't change once it exists. So each sound choice gets its
 * own channel, named after the sound. Pushes arrive as data only, so the app
 * always posts them itself, on the channel for their priority and sound.
 */
object NotificationSounds {
    const val NO_SOUND = "__none__"
    const val SYSTEM_DEFAULT = "default"

    /** The channel for the system's notification sound; servers that don't pick a channel use it. */
    const val DEFAULT_CHANNEL_ID = "mg_notify"
    private const val SILENT_CHANNEL_ID = "mg_notify_silent"
    private const val SOUND_CHANNEL_PREFIX = "mg_notify_sound_"

    /** Priority 2 on a device with Critical Alerts on: through Do Not Disturb, sound played as an alarm by the app. */
    const val CRITICAL_CHANNEL_ID = "mgn_critical"
    /** Priority -1: shown quietly. */
    const val LOW_CHANNEL_ID = "mgn_low"

    /** What Android's notification channels can play. */
    val supportedExtensions = setOf("wav", "mp3", "ogg", "oga", "opus", "m4a", "aac", "flac", "mid", "midi")

    const val MAX_DURATION_MS = 30_000L

    fun channelIdForSound(sound: String): String = when (sound) {
        SYSTEM_DEFAULT, "" -> DEFAULT_CHANNEL_ID
        NO_SOUND -> SILENT_CHANNEL_ID
        else -> SOUND_CHANNEL_PREFIX + MessageDigest.getInstance("SHA-256")
            .digest(sound.toByteArray(Charsets.UTF_8))
            .take(8)
            .joinToString("") { "%02x".format(it) }
    }

    /**
     * A critical notification's sound, played on the alarm stream so it's heard
     * in silent mode, at [volume] (0 to 1) of the alarm volume.
     */
    private var alarmPlayer: android.media.MediaPlayer? = null

    fun playCritical(context: Context, sound: String, volume: Float) {
        alarmPlayer?.release()
        val source: Uri = when (sound) {
            SYSTEM_DEFAULT, NO_SOUND, "" -> Settings.System.DEFAULT_NOTIFICATION_URI
            else -> File(soundsDirectory(context), sound).takeIf { it.exists() }?.let { Uri.fromFile(it) } ?: Settings.System.DEFAULT_NOTIFICATION_URI
        }
        alarmPlayer = runCatching {
            android.media.MediaPlayer().apply {
                setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_ALARM)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                        .build(),
                )
                setDataSource(context, source)
                setVolume(volume.coerceIn(0f, 1f), volume.coerceIn(0f, 1f))
                setOnCompletionListener { it.release(); if (alarmPlayer === it) alarmPlayer = null }
                prepare()
                start()
            }
        }.getOrNull()
    }

    fun soundsDirectory(context: Context): File =
        File(context.filesDir, "Sounds").apply { mkdirs() }

    fun pendingImportsDirectory(context: Context): File =
        File(context.filesDir, "PendingSoundImports").apply { mkdirs() }

    fun soundUri(context: Context, name: String): Uri =
        FileProvider.getUriForFile(context, "${context.packageName}.files", File(soundsDirectory(context), name))

    fun displayName(fileName: String): String = fileName.substringBeforeLast('.', fileName)

    /** The length of an audio file in milliseconds, or null when it can't be read as audio. */
    fun durationMs(file: File): Long? {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(file.absolutePath)
            retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
        } catch (_: Exception) {
            null
        } finally {
            retriever.release()
        }
    }

    fun isImportable(file: File): Boolean = importProblem(file) == null

    /** Why [file] can't be a notification sound (worded as on iOS), or null if it can. */
    fun importProblem(file: File): String? {
        val unusable = "Not an audio file MG Notify can use"
        if (file.extension.lowercase() !in supportedExtensions) return unusable
        val duration = durationMs(file) ?: return unusable
        if (duration > MAX_DURATION_MS) return "Longer than 30 seconds (${(duration + 500) / 1000} seconds)"
        return null
    }

    /**
     * Makes sure the channel for [selectedSound] exists (and the default one,
     * which every server falls back to), and removes channels for sounds that
     * are no longer chosen.
     */
    fun ensureChannels(context: Context, selectedSound: String) {
        val manager = context.getSystemService(NotificationManager::class.java)
        val attributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_NOTIFICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()

        manager.createNotificationChannel(
            NotificationChannel(DEFAULT_CHANNEL_ID, "Notifications", NotificationManager.IMPORTANCE_HIGH).apply {
                setSound(Settings.System.DEFAULT_NOTIFICATION_URI, attributes)
            },
        )

        val selectedChannelId = channelIdForSound(selectedSound)
        when (selectedSound) {
            SYSTEM_DEFAULT -> Unit
            NO_SOUND -> manager.createNotificationChannel(
                NotificationChannel(SILENT_CHANNEL_ID, "Notifications (No Sound)", NotificationManager.IMPORTANCE_HIGH).apply {
                    setSound(null, null)
                },
            )
            else -> {
                val uri = soundUri(context, selectedSound)
                // The system plays channel sounds itself, so it needs to read the file.
                context.grantUriPermission("com.android.systemui", uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                manager.createNotificationChannel(
                    NotificationChannel(
                        selectedChannelId,
                        "Notifications (${displayName(selectedSound)})",
                        NotificationManager.IMPORTANCE_HIGH,
                    ).apply { setSound(uri, attributes) },
                )
            }
        }

        manager.createNotificationChannel(
            NotificationChannel(CRITICAL_CHANNEL_ID, "Critical Alerts", NotificationManager.IMPORTANCE_HIGH).apply {
                description = "Emergency notifications (priority 2). They come through Do Not Disturb, and their sound plays as an alarm."
                setSound(null, null)
                enableVibration(true)
                setBypassDnd(true)
            },
        )
        manager.createNotificationChannel(
            NotificationChannel(LOW_CHANNEL_ID, "Low Priority", NotificationManager.IMPORTANCE_LOW).apply {
                description = "Notifications sent with low priority (-1), shown without sound."
                setSound(null, null)
            },
        )

        manager.notificationChannels
            .map { it.id }
            .filter { it != DEFAULT_CHANNEL_ID && it != selectedChannelId && it.startsWith(DEFAULT_CHANNEL_ID) }
            .forEach { manager.deleteNotificationChannel(it) }
    }
}
