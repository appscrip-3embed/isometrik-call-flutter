package io.isometrik.isometrik_flutter_call

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat

/**
 * Keeps a ringing incoming call alive when the app is in the background or
 * was killed. Android 12+ CallStyle actions and a killed-state FCM ring both
 * need a foreground service; without it the heads-up can hide Answer /
 * Decline and the process can die before the phone rings.
 *
 * [shortService] is enough for the no-answer window and can start from a
 * high-priority FCM wake. The microphone service starts only after Answer.
 */
class IsometrikIncomingCallService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val fromIntent = notificationFrom(intent)
        val notification = fromIntent ?: pendingNotification ?: fallbackNotification(this)
        pendingNotification = null
        // Android requires startForeground after startForegroundService even if we
        // stop immediately (e.g. Answer cleared ringing before onStartCommand ran).
        promoteForeground(notification)
        if (!IsometrikFlutterCallPlugin.isIncomingRingActive()) {
            Log.d(TAG, "incoming FGS promoted then stopped — call no longer ringing")
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
            isForeground = false
            stopSelf()
            return START_NOT_STICKY
        }
        return START_NOT_STICKY
    }

    private fun promoteForeground(notification: Notification) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_SHORT_SERVICE,
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            isForeground = true
        } catch (e: Exception) {
            Log.w(TAG, "startForeground(incoming) failed", e)
            isForeground = false
            try {
                val emergency = fallbackNotification(this)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                    startForeground(
                        NOTIFICATION_ID,
                        emergency,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_SHORT_SERVICE,
                    )
                } else {
                    startForeground(NOTIFICATION_ID, emergency)
                }
                isForeground = true
            } catch (e2: Exception) {
                Log.e(TAG, "emergency startForeground failed", e2)
                stopSelf()
            }
        }
    }

    override fun onDestroy() {
        isForeground = false
        pendingNotification = null
        super.onDestroy()
    }

    companion object {
        private const val TAG = "IsmIncomingCall"
        internal const val NOTIFICATION_ID = 48120
        private const val EXTRA_NOTIFICATION = "notification"
        /** Must match [IsometrikFlutterCallPlugin] incoming channel id. */
        private const val CHANNEL_ID = "isometrik_flutter_call_incoming"

        /** Set after [startForeground] succeeds; used before posting CallStyle. */
        @Volatile
        var isForeground: Boolean = false

        /** Parcelable extras can be dropped on some OEMs; cache the last notification. */
        @Volatile
        private var pendingNotification: Notification? = null

        fun start(context: Context, notification: Notification): Boolean {
            if (!IsometrikFlutterCallPlugin.isIncomingRingActive()) {
                Log.d(TAG, "skip FGS start — call is not ringing")
                return false
            }
            pendingNotification = notification
            val intent = Intent(context, IsometrikIncomingCallService::class.java)
                .putExtra(EXTRA_NOTIFICATION, notification)
            return try {
                ContextCompat.startForegroundService(context, intent)
                true
            } catch (e: Exception) {
                Log.w(TAG, "start failed", e)
                pendingNotification = null
                false
            }
        }

        fun stop(context: Context) {
            isForeground = false
            pendingNotification = null
            context.stopService(Intent(context, IsometrikIncomingCallService::class.java))
        }

        private fun notificationFrom(intent: Intent?): Notification? {
            if (intent == null) return null
            return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(EXTRA_NOTIFICATION, Notification::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra(EXTRA_NOTIFICATION)
            }
        }

        private fun fallbackNotification(context: Context): Notification {
            ensureChannel(context)
            return NotificationCompat.Builder(context, CHANNEL_ID)
                .setSmallIcon(android.R.drawable.sym_call_incoming)
                .setContentTitle("Incoming call")
                .setContentText("Tap to answer")
                .setPriority(NotificationCompat.PRIORITY_MAX)
                .setCategory(NotificationCompat.CATEGORY_CALL)
                .setOngoing(true)
                .build()
        }

        private fun ensureChannel(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            if (manager.getNotificationChannel(CHANNEL_ID) != null) return
            manager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    "Incoming calls",
                    NotificationManager.IMPORTANCE_HIGH,
                ).apply {
                    setBypassDnd(true)
                    lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                },
            )
        }
    }
}