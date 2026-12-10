package io.isometrik.isometrik_flutter_call

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.Person
import androidx.core.content.ContextCompat
import kotlin.math.absoluteValue

/**
 * "Ongoing call" foreground service of type `microphone`.
 *
 * Android 11+ feeds silence to an app that records in the background unless a
 * microphone-type foreground service runs, so without it the other side stops
 * hearing this user as soon as they switch apps. Android 14 only allows the
 * service to start while the app is in the foreground: the call screen starts
 * it when it opens.
 *
 * The notification is a call-style notification with a "Hang up" action and a
 * chronometer once the call is connected.
 */
class IsometrikOngoingCallService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    /** `startForeground` succeeded once; later starts only refresh the notification. */
    private var inForeground = false

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notification = buildNotification(
            title = intent?.getStringExtra(EXTRA_TITLE).orEmpty(),
            hasVideo = intent?.getBooleanExtra(EXTRA_HAS_VIDEO, false) ?: false,
            connectedAtMillis = intent?.getLongExtra(EXTRA_CONNECTED_AT, 0L) ?: 0L,
            callId = intent?.getStringExtra(EXTRA_CALL_ID),
        )
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE,
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            inForeground = true
        } catch (e: Exception) {
            // Background start restriction, or the microphone permission was revoked.
            Log.w(TAG, "startForeground(microphone) failed", e)
            if (inForeground) {
                // Already a foreground service: keep it, just refresh the text.
                try {
                    getSystemService(NotificationManager::class.java)
                        ?.notify(NOTIFICATION_ID, notification)
                } catch (_: Exception) {
                }
            } else {
                stopSelf()
            }
        }
        return START_NOT_STICKY
    }

    /** The app was swiped away: the call cannot continue without its engine. */
    override fun onTaskRemoved(rootIntent: Intent?) {
        stopSelf()
    }

    private fun buildNotification(
        title: String,
        hasVideo: Boolean,
        connectedAtMillis: Long,
        callId: String?,
    ): Notification {
        ensureChannel(this)
        val strings = IsometrikNativeStrings
        val launch = packageManager.getLaunchIntentForPackage(packageName)?.apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val contentIntent = launch?.let {
            PendingIntent.getActivity(
                this,
                0,
                it,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }
        val hangUpIntent = PendingIntent.getBroadcast(
            this,
            3001 + ((callId ?: "").hashCode().absoluteValue % 900),
            Intent(this, IsometrikIncomingActionReceiver::class.java)
                .setAction(ACTION_HANG_UP)
                .setData(Uri.parse("isometrik://ongoing/${callId.orEmpty()}/hangup"))
                .putExtra(EXTRA_CALL_ID, callId),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val caller = Person.Builder()
            .setName(title.ifBlank { if (hasVideo) strings.ongoingVideoCall else strings.ongoingAudioCall })
            .setImportant(true)
            .build()
        val icon = if (hasVideo) {
            android.R.drawable.presence_video_online
        } else {
            android.R.drawable.sym_action_call
        }
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(icon)
            .setStyle(NotificationCompat.CallStyle.forOngoingCall(caller, hangUpIntent))
            .setContentText(if (hasVideo) strings.ongoingVideoCall else strings.ongoingAudioCall)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .apply {
                if (contentIntent != null) setContentIntent(contentIntent)
                if (connectedAtMillis > 0) {
                    setWhen(connectedAtMillis)
                    setShowWhen(true)
                    setUsesChronometer(true)
                } else {
                    setShowWhen(false)
                }
            }
            .build()
    }

    companion object {
        private const val TAG = "IsmOngoingCall"
        private const val CHANNEL_ID = "isometrik_ongoing_call"
        private const val NOTIFICATION_ID = 0x15C6
        private const val EXTRA_TITLE = "title"
        private const val EXTRA_HAS_VIDEO = "hasVideo"
        private const val EXTRA_CONNECTED_AT = "connectedAtMillis"
        internal const val EXTRA_CALL_ID = "callId"
        internal const val ACTION_HANG_UP = "io.isometrik.isometrik_flutter_call.ACTION_HANG_UP"

        private fun ensureChannel(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            // Re-creating updates the user-visible name (e.g. after a language change).
            manager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    IsometrikNativeStrings.ongoingCallsChannelName,
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    setShowBadge(false)
                    setSound(null, null)
                    enableVibration(false)
                    lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                },
            )
        }

        /**
         * Starts the service, or updates its notification when it runs.
         * @return false when Android refused (no microphone permission, or the
         *   app is in the background and the service is not running yet).
         */
        fun start(
            context: Context,
            title: String,
            hasVideo: Boolean,
            connectedAtMillis: Long?,
            callId: String?,
        ): Boolean {
            if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) !=
                PackageManager.PERMISSION_GRANTED
            ) {
                return false
            }
            val intent = Intent(context, IsometrikOngoingCallService::class.java)
                .putExtra(EXTRA_TITLE, title)
                .putExtra(EXTRA_HAS_VIDEO, hasVideo)
                .putExtra(EXTRA_CONNECTED_AT, connectedAtMillis ?: 0L)
                .putExtra(EXTRA_CALL_ID, callId)
            return try {
                // startService, not startForegroundService: if startForeground then
                // fails (Android 14 while-in-use rules), stopSelf must not crash the
                // app with "did not then call startForeground()". From the
                // background this throws, which is the same answer: not started.
                context.startService(intent)
                true
            } catch (e: Exception) {
                Log.w(TAG, "start failed", e)
                false
            }
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, IsometrikOngoingCallService::class.java))
        }
    }
}
