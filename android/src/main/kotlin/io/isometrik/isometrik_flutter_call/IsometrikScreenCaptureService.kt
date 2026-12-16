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
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat

/**
 * Foreground service required by Android 10+ while a MediaProjection is active.
 *
 * Android 14 (API 34) throws a SecurityException from `getMediaProjection()` unless a
 * foreground service of type `mediaProjection` is already running. Start it **after** the
 * user grants the capture consent dialog and **before** LiveKit/WebRTC creates the screen
 * track; stop it when the share ends or the call ends.
 *
 * The service also carries the `microphone` type: sharing moves the app to the background,
 * and Android 11+ feeds silence to background mic capture unless a microphone-type foreground
 * service is running, so the other side would stop hearing this user.
 */
class IsometrikScreenCaptureService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notification = buildNotification()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIFICATION_ID, notification, foregroundTypes())
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            completePending(null)
        } catch (e: Exception) {
            // Missing consent on API 34+ or a background-start restriction.
            Log.e(TAG, "startForeground(mediaProjection) failed", e)
            completePending(e)
            stopSelf()
        }
        return START_NOT_STICKY
    }

    private fun foregroundTypes(): Int {
        var types = ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
        // API 34 throws if the microphone type is requested without RECORD_AUDIO granted.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            types = types or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
        }
        return types
    }

    private fun buildNotification(): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = getSystemService(NotificationManager::class.java)
            manager?.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    IsometrikNativeStrings.screenSharingTitle,
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    setShowBadge(false)
                },
            )
        }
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
        val icon = applicationInfo.icon.takeIf { it != 0 }
            ?: android.R.drawable.ic_menu_share
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(icon)
            .setContentTitle(IsometrikNativeStrings.screenSharingTitle)
            .setContentText(IsometrikNativeStrings.screenSharingText)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .apply { if (contentIntent != null) setContentIntent(contentIntent) }
            .build()
    }

    companion object {
        private const val TAG = "IsmScreenCapture"
        private const val CHANNEL_ID = "isometrik_screen_share"
        private const val NOTIFICATION_ID = 0x15C5

        /** Invoked once the service is in the foreground (null) or failed to get there. */
        private var pendingStart: ((Exception?) -> Unit)? = null

        private fun completePending(error: Exception?) {
            val callback = pendingStart ?: return
            pendingStart = null
            callback(error)
        }

        /**
         * Starts the service and calls [onReady] (main thread) after `startForeground`
         * ran, so WebRTC can safely call `getMediaProjection` right after.
         */
        fun start(context: Context, onReady: (Exception?) -> Unit) {
            completePending(null) // a previous caller must not hang
            pendingStart = onReady
            try {
                val intent = Intent(context, IsometrikScreenCaptureService::class.java)
                // startService (the app is in the foreground right after the consent
                // dialog): a failed startForeground then reports an error through
                // [onReady] instead of crashing the app.
                context.startService(intent)
            } catch (e: Exception) {
                completePending(e)
            }
        }

        fun stop(context: Context) {
            completePending(null)
            context.stopService(Intent(context, IsometrikScreenCaptureService::class.java))
        }
    }
}
