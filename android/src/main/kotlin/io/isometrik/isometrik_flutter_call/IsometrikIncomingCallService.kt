package io.isometrik.isometrik_flutter_call

import android.app.Notification
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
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
        val notification = notificationFrom(intent)
        if (notification == null) {
            stopSelf()
            return START_NOT_STICKY
        }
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
            stopSelf()
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        isForeground = false
        super.onDestroy()
    }

    companion object {
        private const val TAG = "IsmIncomingCall"
        internal const val NOTIFICATION_ID = 48120
        private const val EXTRA_NOTIFICATION = "notification"

        /** Set after [startForeground] succeeds; used before posting CallStyle. */
        @Volatile
        var isForeground: Boolean = false

        fun start(context: Context, notification: Notification): Boolean {
            val intent = Intent(context, IsometrikIncomingCallService::class.java)
                .putExtra(EXTRA_NOTIFICATION, notification)
            return try {
                ContextCompat.startForegroundService(context, intent)
                true
            } catch (e: Exception) {
                Log.w(TAG, "start failed", e)
                false
            }
        }

        fun stop(context: Context) {
            isForeground = false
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
    }
}
