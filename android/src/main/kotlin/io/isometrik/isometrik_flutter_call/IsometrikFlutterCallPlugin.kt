package io.isometrik.isometrik_flutter_call

import android.Manifest
import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.pm.PackageManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.media.Ringtone
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import io.flutter.plugin.common.PluginRegistry
import kotlin.math.absoluteValue
import java.lang.ref.WeakReference

internal class IsometrikIncomingActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val handled = IsometrikFlutterCallPlugin.dispatchIncomingAction(intent)
        // No engine left to end the call: at least drop the ongoing notification.
        if (!handled && intent?.action == IsometrikOngoingCallService.ACTION_HANG_UP) {
            IsometrikOngoingCallService.stop(context)
        }
    }
}

/** IsometrikFlutterCallPlugin */
class IsometrikFlutterCallPlugin :
    FlutterPlugin,
    MethodCallHandler,
    EventChannel.StreamHandler,
    ActivityAware,
    PluginRegistry.RequestPermissionsResultListener {
    private lateinit var channel: MethodChannel
    private lateinit var eventChannel: EventChannel
    private var eventSink: EventChannel.EventSink? = null
    private var activity: Activity? = null
    private var activityBinding: ActivityPluginBinding? = null
    private var pendingPermissionResult: Result? = null
    private val permissionRequestCode = 9107
    private val notificationPermissionRequestCode = 9108
    private var activeCallId: String? = null
    private var outgoingCallId: String? = null
    private var hangupRunnable: Runnable? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private var incomingRingtone: Ringtone? = null
    private var incomingVibrator: Vibrator? = null
    private var applicationContext: Context? = null
    private var incomingCallerName: String? = null
    private var incomingHasVideo: Boolean = false
    private var incomingMetadata: Map<String, Any?> = emptyMap()
    private var pendingIncomingNotificationAfterPermission = false
    private var configuredIncomingRingtoneUri: String? = null
    private val pendingEvents: MutableList<Map<String, Any?>> = mutableListOf()
    private var audioDeviceCallback: AudioDeviceCallback? = null
    private var communicationDeviceListener: Any? = null
    private val emitAudioRoutesRunnable = Runnable { emitAudioRoutes() }

    companion object {
        private const val logTag = "IsometrikFlutterCall"
        private const val maxPendingEvents = 64
        private const val notificationChannelId = "isometrik_flutter_call_incoming"
        private const val incomingNotificationId = 48120
        private const val actionAccept = "io.isometrik.isometrik_flutter_call.ACTION_ACCEPT_INCOMING"
        private const val actionReject = "io.isometrik.isometrik_flutter_call.ACTION_REJECT_INCOMING"
        private const val extraDecision = "decision"
        private const val decisionAccept = "accept"
        private const val decisionReject = "reject"
        @Volatile
        private var activePluginRef: WeakReference<IsometrikFlutterCallPlugin>? = null

        /** @return false when no plugin instance is attached. */
        internal fun dispatchIncomingAction(intent: Intent?): Boolean {
            val plugin = activePluginRef?.get() ?: return false
            plugin.handleIncomingActionIntent(intent)
            return true
        }
    }

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        applicationContext = flutterPluginBinding.applicationContext
        channel = MethodChannel(flutterPluginBinding.binaryMessenger, "isometrik_flutter_call")
        eventChannel =
            EventChannel(flutterPluginBinding.binaryMessenger, "isometrik_flutter_call/events")
        channel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
        activePluginRef = WeakReference(this)
        registerAudioRouteObservers()
    }

    override fun onMethodCall(
        call: MethodCall,
        result: Result
    ) {
        when (call.method) {
            "initialize" -> {
                configuredIncomingRingtoneUri = call.argument<String>("androidIncomingRingtoneUri")?.trim()
                IsometrikNativeStrings.update(call.argument<Any?>("strings"))
                result.success(null)
            }
            "updateUserSession" -> result.success(null)
            "registerForVoipPushes" -> result.success(null)
            "unregisterVoipToken" -> result.success(null)
            "reportIncomingCall" -> handleReportIncomingCall(call, result)
            "startOutgoingCall" -> handleStartOutgoingCall(call, result)
            "endCurrentCall" -> handleEndCurrentCall(call, result)
            "startCallTone" -> {
                val tone = call.argument<String>("tone").orEmpty()
                if (IsometrikCallTonePlayer.play(tone)) {
                    result.success(null)
                } else {
                    result.error("invalid_args", "unknown tone '$tone'", null)
                }
            }
            "stopCallTone" -> {
                // `restoreAudioMode` is iOS-only: tones never change the Android audio mode.
                IsometrikCallTonePlayer.stop()
                result.success(null)
            }
            "startOngoingCallService" -> {
                val context = applicationContext
                if (context != null) {
                    IsometrikOngoingCallService.start(
                        context,
                        title = call.argument<String>("title").orEmpty(),
                        hasVideo = call.argument<Boolean>("hasVideo") ?: false,
                        connectedAtMillis = call.argument<Number>("connectedAtMillis")?.toLong(),
                        callId = call.argument<String>("callId") ?: activeCallId,
                    )
                }
                result.success(null)
            }
            "stopOngoingCallService" -> {
                applicationContext?.let { IsometrikOngoingCallService.stop(it) }
                result.success(null)
            }
            "setMute" -> handleSetMute(call, result)
            "setSpeaker" -> handleSetSpeaker(call, result)
            "getAudioRoutes" -> result.success(buildAudioRoutes())
            // Selection goes through flutter_webrtc's AudioSwitch from Dart
            // (`Hardware.selectAudioOutput`) so the two never fight over the route.
            "setAudioRoute" -> result.success(null)
            "reportOutgoingCallConnected" -> handleReportOutgoingCallConnected(result)
            "scheduleHangup" -> handleScheduleHangup(call, result)
            "cancelScheduledHangup" -> {
                cancelScheduledHangup()
                result.success(null)
            }

            "canMakeOutgoingCall" -> {
                result.success(true)
            }

            "wasCallKitReportedNatively" -> {
                result.success(false)
            }

            "iosBeginVoipCallAudio",
            "iosRefreshVoipCallAudio",
            "iosEndVoipCallAudio",
            "iosHandoffVoipCallAudioToLiveKit",
            "reactivateIosCallAudioSession" -> {
                // iOS-only; Android uses MODE_IN_COMMUNICATION on accept + LiveKit audio management.
                result.success(null)
            }

            "requestRuntimePermissions" -> {
                handleRequestRuntimePermissions(call, result)
            }

            "getIosPushKitDiagnostics" -> {
                // iOS-only persisted buffer; Flutter shares the channel name cross-platform.
                result.success(emptyList<Map<String, Any>>())
            }

            "clearIosPushKitDiagnostics" -> result.success(null)

            "startScreenCaptureService" -> {
                val context = applicationContext ?: activity
                if (context == null) {
                    result.error("no_context", "Plugin is not attached", null)
                } else {
                    IsometrikScreenCaptureService.start(context) { error ->
                        if (error == null) {
                            result.success(null)
                        } else {
                            result.error("screen_capture_service", error.message, null)
                        }
                    }
                }
            }

            "stopScreenCaptureService" -> {
                applicationContext?.let { IsometrikScreenCaptureService.stop(it) }
                result.success(null)
            }

            else -> result.notImplemented()
        }
    }

    private fun handleReportIncomingCall(call: MethodCall, result: Result) {
        val callerName = call.argument<String>("callerName")
        val callId = call.argument<String>("callId")
        if (callerName.isNullOrBlank() || callId.isNullOrBlank()) {
            result.error("invalid_args", "callerName and callId are required", null)
            return
        }
        val hasVideo = call.argument<Boolean>("hasVideo") ?: false
        val metadata = normalizeMetadata(call.argument<Any?>("metadata"))
        val incomingDisplayName = resolveIncomingDisplayName(callerName, metadata)
        activeCallId = callId
        outgoingCallId = null
        incomingCallerName = incomingDisplayName
        incomingHasVideo = hasVideo
        incomingMetadata = metadata
        startIncomingRingtone()
        showIncomingCallNotificationOrRequestPermission()
        sendEvent(
            "incomingCallReported",
            mapOf(
                "callId" to callId,
                "callerName" to incomingDisplayName,
                "hasVideo" to hasVideo,
                "metadata" to metadata
            )
        )
        result.success(null)
    }

    private fun handleStartOutgoingCall(call: MethodCall, result: Result) {
        val calleeName = call.argument<String>("calleeName")
        val callId = call.argument<String>("callId")
        if (calleeName.isNullOrBlank() || callId.isNullOrBlank()) {
            result.error("invalid_args", "calleeName and callId are required", null)
            return
        }
        val hasVideo = call.argument<Boolean>("hasVideo") ?: false
        val metadata = normalizeMetadata(call.argument<Any?>("metadata"))
        activeCallId = callId
        outgoingCallId = callId
        stopIncomingRingtone()
        cancelIncomingCallNotification()
        sendEvent(
            "outgoingCallStarted",
            mapOf(
                "callId" to callId,
                "calleeName" to calleeName,
                "hasVideo" to hasVideo,
                "metadata" to metadata
            )
        )
        result.success(null)
    }

    /**
     * Ends [callId] (default: the current call). `reason` is echoed in the
     * `callEnded` event (`local`, `remoteEnded`, `unanswered`, ...).
     *
     * During call waiting the ringing call owns [activeCallId]; ending the
     * other call must not silence it, so only the event is sent then.
     */
    private fun handleEndCurrentCall(call: MethodCall, result: Result) {
        val reason = call.argument<String>("reason")?.takeIf { it.isNotBlank() } ?: "local"
        val requested = call.argument<String>("callId")?.takeIf { it.isNotBlank() }
        val current = activeCallId
        if (requested != null && requested != current) {
            sendEvent(
                "callEnded",
                mapOf("callId" to requested, "meetingId" to requested, "reason" to reason)
            )
            result.success(null)
            return
        }
        cancelScheduledHangup()
        stopIncomingRingtone()
        cancelIncomingCallNotification()
        if (current != null) {
            sendEvent(
                "callEnded",
                mapOf("callId" to current, "meetingId" to current, "reason" to reason)
            )
        }
        activeCallId = null
        outgoingCallId = null
        result.success(null)
    }

    private fun handleSetMute(call: MethodCall, result: Result) {
        val isMuted = call.argument<Boolean>("isMuted") ?: false
        sendEvent(
            "muteUpdated",
            mapOf(
                "isMuted" to isMuted,
                "callId" to activeCallId
            )
        )
        result.success(null)
    }

    // region Audio routes

    private fun audioManager(): AudioManager? =
        (applicationContext ?: activity)?.getSystemService(Context.AUDIO_SERVICE) as? AudioManager

    /**
     * Outputs for the in-call route menu. Ids match flutter_webrtc's AudioSwitch kinds
     * (`earpiece`, `speaker`, `bluetooth`, `wired-headset`) so Dart can pass them to
     * `Hardware.selectAudioOutput`.
     */
    private fun buildAudioRoutes(): List<Map<String, Any?>> {
        val am = audioManager() ?: return emptyList()
        val context = applicationContext ?: activity ?: return emptyList()
        var bluetoothName: String? = null
        var wiredName: String? = null
        for (device in am.getDevices(AudioManager.GET_DEVICES_OUTPUTS)) {
            when (routeIdForDeviceType(device.type)) {
                "bluetooth" -> if (bluetoothName == null) bluetoothName = device.productName?.toString()
                "wired-headset" -> if (wiredName == null) wiredName = device.productName?.toString()
            }
        }
        val selected = currentAudioRouteId(am)
        val routes = mutableListOf<Map<String, Any?>>()
        val hasEarpiece = context.packageManager.hasSystemFeature(PackageManager.FEATURE_TELEPHONY)
        // A wired headset replaces the earpiece (AudioSwitch drops it too).
        if (hasEarpiece && wiredName == null) {
            routes.add(audioRoute("earpiece", "Phone", "receiver", selected))
        }
        routes.add(audioRoute("speaker", "Speaker", "speaker", selected))
        bluetoothName?.let {
            routes.add(audioRoute("bluetooth", it.ifBlank { "Bluetooth" }, "bluetooth", selected))
        }
        wiredName?.let {
            routes.add(audioRoute("wired-headset", it.ifBlank { "Headphones" }, "wired", selected))
        }
        return routes
    }

    private fun audioRoute(id: String, name: String, type: String, selectedId: String) =
        mapOf("id" to id, "name" to name, "type" to type, "selected" to (id == selectedId))

    private fun routeIdForDeviceType(type: Int): String? = when (type) {
        AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> "earpiece"
        AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "speaker"
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
        26 /* TYPE_BLE_HEADSET */,
        27 /* TYPE_BLE_SPEAKER */ -> "bluetooth"
        AudioDeviceInfo.TYPE_WIRED_HEADSET,
        AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
        AudioDeviceInfo.TYPE_USB_HEADSET -> "wired-headset"
        else -> null
    }

    @Suppress("DEPRECATION")
    private fun currentAudioRouteId(am: AudioManager): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            am.communicationDevice?.let { device ->
                routeIdForDeviceType(device.type)?.let { return it }
            }
        }
        return when {
            am.isBluetoothScoOn -> "bluetooth"
            am.isSpeakerphoneOn -> "speaker"
            am.isWiredHeadsetOn -> "wired-headset"
            else -> "earpiece"
        }
    }

    /** Debounced: AudioSwitch re-selects a device right after a connect / disconnect. */
    private fun scheduleAudioRoutesEmit() {
        mainHandler.removeCallbacks(emitAudioRoutesRunnable)
        mainHandler.postDelayed(emitAudioRoutesRunnable, 400)
    }

    private fun emitAudioRoutes() {
        // Not queued like other events: only the latest state matters.
        val sink = eventSink ?: return
        try {
            sink.success(
                mapOf(
                    "type" to "audioRoutesChanged",
                    "payload" to mapOf("routes" to buildAudioRoutes(), "callId" to activeCallId)
                )
            )
        } catch (_: Throwable) {
        }
    }

    private fun registerAudioRouteObservers() {
        val am = audioManager() ?: return
        if (audioDeviceCallback == null) {
            val callback = object : AudioDeviceCallback() {
                override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>?) =
                    scheduleAudioRoutesEmit()

                override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>?) =
                    scheduleAudioRoutesEmit()
            }
            am.registerAudioDeviceCallback(callback, mainHandler)
            audioDeviceCallback = callback
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && communicationDeviceListener == null) {
            val listener = AudioManager.OnCommunicationDeviceChangedListener { scheduleAudioRoutesEmit() }
            val ctx = applicationContext ?: return
            am.addOnCommunicationDeviceChangedListener(ContextCompat.getMainExecutor(ctx), listener)
            communicationDeviceListener = listener
        }
    }

    private fun unregisterAudioRouteObservers() {
        mainHandler.removeCallbacks(emitAudioRoutesRunnable)
        val am = audioManager()
        audioDeviceCallback?.let { am?.unregisterAudioDeviceCallback(it) }
        audioDeviceCallback = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            (communicationDeviceListener as? AudioManager.OnCommunicationDeviceChangedListener)?.let {
                am?.removeOnCommunicationDeviceChangedListener(it)
            }
        }
        communicationDeviceListener = null
    }

    // endregion

    private fun handleSetSpeaker(call: MethodCall, result: Result) {
        val isSpeakerOn = call.argument<Boolean>("isSpeakerOn") ?: false
        sendEvent(
            "speakerUpdated",
            mapOf(
                "isSpeakerOn" to isSpeakerOn,
                "callId" to activeCallId
            )
        )
        result.success(null)
    }

    private fun handleReportOutgoingCallConnected(result: Result) {
        stopIncomingRingtone()
        cancelIncomingCallNotification()
        sendEvent("outgoingCallConnected", mapOf("callId" to (outgoingCallId ?: activeCallId)))
        outgoingCallId = null
        result.success(null)
    }

    private fun handleScheduleHangup(call: MethodCall, result: Result) {
        val seconds = (call.argument<Number>("seconds") ?: 60).toDouble()
        scheduleHangup(seconds)
        result.success(null)
    }

    private fun scheduleHangup(seconds: Double) {
        cancelScheduledHangup()
        val runnable = Runnable {
            stopIncomingRingtone()
            cancelIncomingCallNotification()
            sendEvent("scheduledHangupFired", emptyMap<String, Any>())
            val callId = activeCallId
            if (callId != null) {
                sendEvent(
                    "callEnded",
                    mapOf("callId" to callId, "meetingId" to callId, "reason" to "unanswered")
                )
            }
            activeCallId = null
            outgoingCallId = null
            hangupRunnable = null
        }
        hangupRunnable = runnable
        mainHandler.postDelayed(runnable, (seconds * 1000).toLong())
    }

    private fun cancelScheduledHangup() {
        val runnable = hangupRunnable ?: return
        mainHandler.removeCallbacks(runnable)
        hangupRunnable = null
    }

    private fun resolveIncomingRingtoneUri(): Uri? {
        val customUri = configuredIncomingRingtoneUri
            ?.takeIf { it.isNotBlank() }
            ?.let { raw ->
                try {
                    Uri.parse(raw)
                } catch (_: Throwable) {
                    null
                }
            }
        val resolved =
            customUri
                ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
                ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
        if (customUri != null && resolved == null) {
            Log.w(logTag, "Custom ringtone URI invalid/unavailable, falling back to default")
        }
        return resolved
    }

    private fun startIncomingRingtone() {
        stopIncomingRingtone()
        val context = applicationContext ?: activity ?: return
        startIncomingVibration(context)
        val uri = resolveIncomingRingtoneUri() ?: return

        // Ensure ringtone playback happens on the main thread.
        mainHandler.post {
            try {
                stopIncomingRingtone()
                val ringtone = RingtoneManager.getRingtone(context, uri) ?: return@post
                if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.P) {
                    ringtone.isLooping = true
                }
                // Ensure the ringtone is routed through the "ring" audio stream.
                ringtone.audioAttributes = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .apply {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                            setLegacyStreamType(android.media.AudioManager.STREAM_RING)
                        }
                    }
                    .build()
                ringtone.play()
                incomingRingtone = ringtone
            } catch (t: Throwable) {
                Log.e(logTag, "startIncomingRingtone failed", t)
                incomingRingtone = null
            }
        }
    }

    private fun stopIncomingRingtone() {
        stopIncomingVibration()
        try {
            incomingRingtone?.stop()
        } catch (_: Throwable) {
            // Ignore stop errors from device-specific ringtone implementations.
        } finally {
            incomingRingtone = null
        }
    }

    // Repeating ring-style vibration (1s on / 1s off) until answered or ended.
    // Skipped in silent mode, like the system dialer; the "ringtone" usage lets
    // the OS apply the user's "vibrate for calls" setting.
    private fun startIncomingVibration(context: Context) {
        stopIncomingVibration()
        try {
            val audio = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            if (audio?.ringerMode == AudioManager.RINGER_MODE_SILENT) return
            val vibrator =
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    (context.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager)
                        ?.defaultVibrator
                } else {
                    @Suppress("DEPRECATION")
                    context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
                } ?: return
            if (!vibrator.hasVibrator()) return
            val pattern = longArrayOf(0, 1000, 1000)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val attrs = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build()
                @Suppress("DEPRECATION")
                vibrator.vibrate(VibrationEffect.createWaveform(pattern, 0), attrs)
            } else {
                @Suppress("DEPRECATION")
                vibrator.vibrate(pattern, 0)
            }
            incomingVibrator = vibrator
        } catch (t: Throwable) {
            Log.w(logTag, "startIncomingVibration failed", t)
            incomingVibrator = null
        }
    }

    private fun stopIncomingVibration() {
        try {
            incomingVibrator?.cancel()
        } catch (_: Throwable) {
            // Ignore device-specific vibrator errors.
        } finally {
            incomingVibrator = null
        }
    }

    private fun showIncomingCallNotificationOrRequestPermission() {
        val context = applicationContext ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted =
                ContextCompat.checkSelfPermission(
                    context,
                    Manifest.permission.POST_NOTIFICATIONS
                ) == PackageManager.PERMISSION_GRANTED
            if (!granted) {
                val hostActivity = activity
                if (hostActivity != null) {
                    pendingIncomingNotificationAfterPermission = true
                    ActivityCompat.requestPermissions(
                        hostActivity,
                        arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                        notificationPermissionRequestCode
                    )
                }
                // Fall back to event-driven in-app UI if host denies/hasn't granted permission.
                sendEvent(
                    "incomingNotificationPermissionRequired",
                    mapOf("callId" to activeCallId, "callerName" to incomingCallerName)
                )
                return
            }
        }
        showIncomingCallNotification()
    }

    private fun showIncomingCallNotification() {
        val context = applicationContext ?: return
        val callId = activeCallId ?: return

        ensureIncomingChannel(context)
        val launchActivityPendingIntent = createLaunchActivityPendingIntent(context)

        val acceptIntent =
            Intent(context, IsometrikIncomingActionReceiver::class.java)
                .setAction(actionAccept)
                .setData(Uri.parse("isometrik://incoming/$callId/accept"))
                .putExtra(extraDecision, decisionAccept)
                .putExtra("callId", callId)
        val acceptPendingIntent =
            PendingIntent.getBroadcast(
                context,
                101 + (callId.hashCode().absoluteValue % 900),
                acceptIntent,
                PendingIntent.FLAG_CANCEL_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )

        val rejectIntent =
            Intent(context, IsometrikIncomingActionReceiver::class.java)
                .setAction(actionReject)
                .setData(Uri.parse("isometrik://incoming/$callId/reject"))
                .putExtra(extraDecision, decisionReject)
                .putExtra("callId", callId)
        val rejectPendingIntent =
            PendingIntent.getBroadcast(
                context,
                2001 + (callId.hashCode().absoluteValue % 900),
                rejectIntent,
                PendingIntent.FLAG_CANCEL_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )

        val strings = IsometrikNativeStrings
        val callKind = if (incomingHasVideo) strings.incomingVideoCall else strings.incomingAudioCall
        val caller = incomingCallerName ?: callKind
        val ringtoneUri = resolveIncomingRingtoneUri()
        val builder = NotificationCompat.Builder(context, notificationChannelId)
            .setSmallIcon(android.R.drawable.sym_call_incoming)
            .setContentTitle(callKind)
            .setContentText(caller)
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setOngoing(true)
            .setAutoCancel(false)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            // Must alert on every incoming notification update.
            // Using a fixed notification id would otherwise suppress the sound.
            .setOnlyAlertOnce(false)
            .setContentIntent(acceptPendingIntent)
            .setFullScreenIntent(launchActivityPendingIntent ?: acceptPendingIntent, true)

        if (ringtoneUri != null) {
            builder.setSound(ringtoneUri)
        } else {
            // Pre-O fallback when no explicit URI is available.
            builder.setDefaults(android.app.Notification.DEFAULT_SOUND)
        }

        builder.addAction(
            NotificationCompat.Action(
                android.R.drawable.ic_menu_close_clear_cancel,
                strings.decline,
                rejectPendingIntent
            )
        )
        builder.addAction(
            NotificationCompat.Action(
                android.R.drawable.ic_menu_call,
                strings.accept,
                acceptPendingIntent
            )
        )
        try {
            NotificationManagerCompat.from(context).notify(incomingNotificationId, builder.build())
        } catch (e: Throwable) {
            // Never crash host app from notification posting.
            Log.e(logTag, "Failed to post incoming notification", e)
        }

        // Keep payload reference available for Accept event parity.
        incomingMetadata = incomingMetadata + mapOf(
            "meetingId" to callId
        )
    }

    private fun createLaunchActivityPendingIntent(context: Context): PendingIntent? {
        val launchIntent = context.packageManager.getLaunchIntentForPackage(context.packageName) ?: return null
        launchIntent.addFlags(
            Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
        )
        return PendingIntent.getActivity(
            context,
            103,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun cancelIncomingCallNotification() {
        val context = applicationContext ?: return
        NotificationManagerCompat.from(context).cancel(incomingNotificationId)
    }

    private fun ensureIncomingChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        val existing = manager.getNotificationChannel(notificationChannelId)
        val desiredUri = resolveIncomingRingtoneUri()

        // If channel exists but sound differs from what we want, recreate it so
        // Android doesn't keep the old sound configuration.
        if (existing != null) {
            val currentUri = existing.sound
            if (desiredUri != null) {
                if (currentUri == desiredUri) return
                manager.deleteNotificationChannel(notificationChannelId)
            } else {
                // No desired sound URI (unexpected). Keep existing channel to avoid churn.
                return
            }
        }

        val channel = NotificationChannel(
            notificationChannelId,
            IsometrikNativeStrings.incomingCallsChannelName,
            NotificationManager.IMPORTANCE_HIGH
        ).apply {
            lockscreenVisibility = android.app.Notification.VISIBILITY_PUBLIC
            setShowBadge(false)
            enableVibration(true)
            val attrs =
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build()
            setSound(desiredUri, attrs)
        }
        manager.createNotificationChannel(channel)
    }

    private fun handleIncomingActionIntent(intent: Intent?) {
        val context = applicationContext ?: return
        val action = intent?.action
        val decision = intent?.getStringExtra(extraDecision)
        Log.d(logTag, "Incoming action raw: action=$action decision=$decision")
        try {
            when {
                action == IsometrikOngoingCallService.ACTION_HANG_UP -> {
                    Log.d(logTag, "Ongoing call action: HANG UP")
                    sendEvent(
                        "ongoingCallHangUp",
                        mapOf("callId" to intent.getStringExtra(IsometrikOngoingCallService.EXTRA_CALL_ID))
                    )
                }

                decision == decisionAccept || action == actionAccept -> {
                    Log.d(logTag, "Incoming action: ACCEPT")
                    cancelScheduledHangup()
                    stopIncomingRingtone()
                    cancelIncomingCallNotification()
                    // Route mic/speaker for VoIP when waking from notification / lock (LiveKit/WebRTC
                    // expect communication mode; ringtone may have left another mode active).
                    try {
                        val am = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
                        am?.mode = AudioManager.MODE_IN_COMMUNICATION
                    } catch (t: Throwable) {
                        Log.w(logTag, "Could not set MODE_IN_COMMUNICATION", t)
                    }
                    val callId = activeCallId
                    if (callId != null) {
                        sendEvent(
                            "callAnswered",
                            mapOf(
                                "callId" to callId,
                                "meetingId" to callId,
                                "metadata" to incomingMetadata
                            )
                        )
                    }
                    val launchIntent =
                        context.packageManager.getLaunchIntentForPackage(context.packageName)
                    if (launchIntent != null) {
                        launchIntent.addFlags(
                            Intent.FLAG_ACTIVITY_NEW_TASK or
                                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                                Intent.FLAG_ACTIVITY_CLEAR_TOP
                        )
                        context.startActivity(launchIntent)
                    }
                }

                decision == decisionReject || action == actionReject -> {
                    Log.d(logTag, "Incoming action: REJECT")
                    cancelScheduledHangup()
                    stopIncomingRingtone()
                    cancelIncomingCallNotification()
                    val callId = activeCallId
                    if (callId != null) {
                        sendEvent(
                            "callEnded",
                            mapOf("callId" to callId, "meetingId" to callId, "reason" to "local")
                        )
                    }
                    activeCallId = null
                    outgoingCallId = null
                }
            }
        } catch (t: Throwable) {
            Log.e(logTag, "Failed to handle incoming notification action", t)
        }
    }

    private fun sendEvent(type: String, payload: Map<String, Any?>) {
        val event = mapOf("type" to type, "payload" to payload)
        val sink = eventSink
        if (sink == null) {
            queueEvent(event)
            return
        }
        try {
            sink.success(event)
        } catch (_: Throwable) {
            queueEvent(event)
        }
    }

    /** Held until Dart listens; capped so a headless engine cannot grow it forever. */
    private fun queueEvent(event: Map<String, Any?>) {
        if (pendingEvents.size >= maxPendingEvents) pendingEvents.removeAt(0)
        pendingEvents.add(event)
    }

    private fun normalizeMetadata(raw: Any?): Map<String, Any?> {
        return if (raw is Map<*, *>) {
            raw.entries.associate { (k, v) -> (k?.toString() ?: "") to v }
        } else {
            emptyMap()
        }
    }

    /**
     * Incoming title: the group name for a group call (never the caller, never a
     * "(Group)" suffix), otherwise the caller name Dart resolved. 1:1 meetings
     * always carry the placeholder description "NA", so a real title means a group.
     */
    private fun resolveIncomingDisplayName(baseCallerName: String, metadata: Map<String, Any?>): String {
        for (key in listOf("meetingDescription", "groupName", "conversationTitle")) {
            val title = (metadata[key] as? String)?.trim().orEmpty()
            if (title.isNotEmpty() && !title.equals("NA", ignoreCase = true)) return title
        }
        return baseCallerName
    }

    private fun handleRequestRuntimePermissions(call: MethodCall, result: Result) {
        val hostActivity = activity
            ?: run {
                result.error(
                    "no_activity",
                    "Cannot request permissions without an attached Activity.",
                    null
                )
                return
            }

        if (pendingPermissionResult != null) {
            result.error("permission_in_progress", "Another permission request is in progress.", null)
            return
        }

        val requestMicrophone = call.argument<Boolean>("requestMicrophone") ?: false
        val requestCamera = call.argument<Boolean>("requestCamera") ?: false
        val requestedPermissions = mutableListOf<String>()
        if (requestMicrophone) requestedPermissions.add(Manifest.permission.RECORD_AUDIO)
        if (requestCamera) requestedPermissions.add(Manifest.permission.CAMERA)

        if (requestedPermissions.isEmpty()) {
            result.success(
                mapOf(
                    "microphoneGranted" to true,
                    "cameraGranted" to true,
                    "requiresSettingsAction" to false
                )
            )
            return
        }

        var allAlreadyGranted = true
        for (permission in requestedPermissions) {
            if (ContextCompat.checkSelfPermission(hostActivity, permission) != PackageManager.PERMISSION_GRANTED) {
                allAlreadyGranted = false
                break
            }
        }
        if (allAlreadyGranted) {
            result.success(
                mapOf(
                    "microphoneGranted" to true,
                    "cameraGranted" to true,
                    "requiresSettingsAction" to false
                )
            )
            return
        }

        // Bluetooth headsets (Android 12+): asked together with the microphone, only
        // when the host app declares it. Optional: a denial never blocks the call.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            hostDeclaresPermission(hostActivity, Manifest.permission.BLUETOOTH_CONNECT) &&
            ContextCompat.checkSelfPermission(hostActivity, Manifest.permission.BLUETOOTH_CONNECT) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            requestedPermissions.add(Manifest.permission.BLUETOOTH_CONNECT)
        }

        pendingPermissionResult = result
        ActivityCompat.requestPermissions(
            hostActivity,
            requestedPermissions.toTypedArray(),
            permissionRequestCode
        )
    }

    private fun hostDeclaresPermission(context: Context, permission: String): Boolean = try {
        val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.packageManager.getPackageInfo(
                context.packageName,
                PackageManager.PackageInfoFlags.of(PackageManager.GET_PERMISSIONS.toLong()),
            )
        } else {
            @Suppress("DEPRECATION")
            context.packageManager.getPackageInfo(context.packageName, PackageManager.GET_PERMISSIONS)
        }
        info.requestedPermissions?.contains(permission) == true
    } catch (_: Exception) {
        false
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        cancelScheduledHangup()
        stopIncomingRingtone()
        cancelIncomingCallNotification()
        IsometrikCallTonePlayer.stop()
        // The engine runs the call; without it the ongoing notification would lie.
        applicationContext?.let { IsometrikOngoingCallService.stop(it) }
        unregisterAudioRouteObservers()
        activePluginRef = null
        channel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        applicationContext = null
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
        val sink = eventSink ?: return
        if (pendingEvents.isEmpty()) return
        val snapshot = pendingEvents.toList()
        pendingEvents.clear()
        for (event in snapshot) {
            try {
                sink.success(event)
            } catch (_: Throwable) {
                pendingEvents.add(event)
            }
        }
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        activityBinding = binding
        binding.addRequestPermissionsResultListener(this)
    }

    // The ringtone and the no-answer timer belong to the call, not the Activity:
    // rotating the screen or leaving the app must not silence an incoming call.
    override fun onDetachedFromActivityForConfigChanges() {
        activityBinding?.removeRequestPermissionsResultListener(this)
        activityBinding = null
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        onAttachedToActivity(binding)
    }

    override fun onDetachedFromActivity() {
        // The permission dialog's answer can no longer arrive; don't leave Dart waiting.
        pendingPermissionResult?.error("no_activity", "Activity detached during permission request", null)
        pendingPermissionResult = null
        activityBinding?.removeRequestPermissionsResultListener(this)
        activityBinding = null
        activity = null
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ): Boolean {
        if (requestCode == notificationPermissionRequestCode) {
            val granted =
                grantResults.any { it == PackageManager.PERMISSION_GRANTED }
            if (granted && pendingIncomingNotificationAfterPermission && activeCallId != null) {
                showIncomingCallNotification()
            }
            pendingIncomingNotificationAfterPermission = false
            if (!granted) {
                sendEvent(
                    "incomingNotificationPermissionDenied",
                    mapOf("callId" to activeCallId, "callerName" to incomingCallerName)
                )
            }
            return true
        }
        if (requestCode != permissionRequestCode) return false

        val result = pendingPermissionResult ?: return false
        pendingPermissionResult = null

        var microphoneGranted = true
        var cameraGranted = true
        var requiresSettingsAction = false

        for (i in permissions.indices) {
            val permission = permissions[i]
            val granted = grantResults.getOrNull(i) == PackageManager.PERMISSION_GRANTED
            if (permission == Manifest.permission.RECORD_AUDIO) {
                microphoneGranted = granted
            } else if (permission == Manifest.permission.CAMERA) {
                cameraGranted = granted
            } else {
                // Optional (Bluetooth): never sends the user to Settings.
                continue
            }
            if (!granted && activity != null && !ActivityCompat.shouldShowRequestPermissionRationale(activity!!, permission)) {
                requiresSettingsAction = true
            }
        }

        result.success(
            mapOf(
                "microphoneGranted" to microphoneGranted,
                "cameraGranted" to cameraGranted,
                "requiresSettingsAction" to requiresSettingsAction
            )
        )
        return true
    }
}
