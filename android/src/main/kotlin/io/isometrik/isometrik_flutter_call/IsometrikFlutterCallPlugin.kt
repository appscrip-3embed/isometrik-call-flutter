package io.isometrik.isometrik_flutter_call

import android.Manifest
import android.app.Activity
import android.app.ActivityManager
import android.app.Application
import android.app.Notification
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
import android.os.PowerManager
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import android.view.WindowManager
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.Person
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
        IsometrikFlutterCallPlugin.dispatchIncomingAction(context, intent)
    }
}

/** IsometrikFlutterCallPlugin */
class IsometrikFlutterCallPlugin :
    FlutterPlugin,
    MethodCallHandler,
    EventChannel.StreamHandler,
    ActivityAware,
    PluginRegistry.RequestPermissionsResultListener,
    PluginRegistry.NewIntentListener {
    private lateinit var channel: MethodChannel
    private lateinit var eventChannel: EventChannel
    private var eventSink: EventChannel.EventSink? = null
    private var activity: Activity? = null
    private var activityBinding: ActivityPluginBinding? = null
    private var pendingPermissionResult: Result? = null
    private val permissionRequestCode = 9107
    private val notificationPermissionRequestCode = 9108
    private var applicationContext: Context? = null
    private var pendingIncomingNotificationAfterPermission = false
    private val pendingEvents: MutableList<Map<String, Any?>> = mutableListOf()
    private var audioDeviceCallback: AudioDeviceCallback? = null
    private var communicationDeviceListener: Any? = null
    private val emitAudioRoutesRunnable = Runnable { emitAudioRoutes() }

    /** Route picked from the in-call menu, pinned again once LiveKit's AudioSwitch has re-picked. */
    private var pinnedAudioRouteId: String? = null
    private val repinAudioRouteRunnable = Runnable {
        pinnedAudioRouteId?.let { applyAudioRoute(it) }
        pinnedAudioRouteId = null
        scheduleAudioRoutesEmit()
    }

    companion object {
        private const val logTag = "IsometrikFlutterCall"
        private const val maxPendingEvents = 64
        private const val notificationChannelId = "isometrik_flutter_call_incoming"
        private const val incomingNotificationId = 48120
        private const val actionAccept = "io.isometrik.isometrik_flutter_call.ACTION_ACCEPT_INCOMING"
        private const val actionReject = "io.isometrik.isometrik_flutter_call.ACTION_REJECT_INCOMING"
        private const val actionOpenIncoming = "io.isometrik.isometrik_flutter_call.ACTION_OPEN_INCOMING"
        private const val extraDecision = "decision"
        private const val extraCallId = "callId"
        private const val extraCallerName = "callerName"
        private const val extraHasVideo = "hasVideo"
        private const val extraPostedAt = "postedAt"
        private const val extraAcceptToken = "acceptToken"

        /** App-private storage of the ringing call's Accept token (survives a process restart). */
        private const val prefsName = "io.isometrik.isometrik_flutter_call"
        private const val pendingIncomingMetadataPrefix = "pending_incoming_metadata:"
        private const val acceptTokenKey = "acceptToken"
        private const val decisionAccept = "accept"
        private const val decisionReject = "reject"

        @Volatile
        private var incomingNotificationSeq = 0

        private var pendingIncomingNotificationUpgrade: Runnable? = null

        /** True while [ringingCallId] is set — blocks stray FGS starts after Answer. */
        fun isIncomingRingActive(): Boolean = ringingCallId != null

        private fun cancelIncomingNotificationUpgrade() {
            incomingNotificationSeq++
            pendingIncomingNotificationUpgrade?.let { mainHandler.removeCallbacks(it) }
            pendingIncomingNotificationUpgrade = null
        }

        /** Rings at most this long when Dart never schedules its no-answer timer. */
        private const val fallbackRingSeconds = 60.0
        /** Metadata key: seconds to ring before "unanswered" (not shown, not echoed). */
        private const val ringSecondsKey = "ringSeconds"

        /** An Accept older than this is a stale intent (e.g. the app restored from Recents). */
        private const val maxAcceptAgeMillis = 3 * 60 * 1000L

        // region Process-wide call state
        //
        // One process can run several Flutter engines: the app's UI engine and, for
        // example, firebase_messaging's background engine that rings for an FCM push.
        // A ringing or active call belongs to the process, so whichever engine is
        // around can answer, end or silence it. Everything here runs on the main thread.

        private val mainHandler = Handler(Looper.getMainLooper())
        private val plugins = mutableListOf<WeakReference<IsometrikFlutterCallPlugin>>()
        private var activeCallId: String? = null
        private var outgoingCallId: String? = null

        /** The incoming call ringing now (notification + ringtone), and the engine that reported it. */
        private var ringingCallId: String? = null
        private var ringReporterRef: WeakReference<IsometrikFlutterCallPlugin>? = null

        /** Engines that own the "Ongoing call" service / a call tone (stopped when that engine goes). */
        private var ongoingServiceOwnerRef: WeakReference<IsometrikFlutterCallPlugin>? = null
        private var toneOwnerRef: WeakReference<IsometrikFlutterCallPlugin>? = null

        private var hangupRunnable: Runnable? = null
        private var incomingRingtone: Ringtone? = null
        private var incomingVibrator: Vibrator? = null
        private var incomingWakeLock: PowerManager.WakeLock? = null
        private var incomingCallerName: String? = null
        private var incomingHasVideo: Boolean = false
        private var incomingMetadata: Map<String, Any?> = emptyMap()
        private var configuredIncomingRingtoneUri: String? = null

        /** Dart shows its own incoming screen while the app is in front (IsometrikIncomingCallPage). */
        private var inAppIncomingUi = false

        /** `androidShowCallOverLockScreen`: Activity over the lock screen during a call. */
        private var showCallOverLockScreen = false

        /** Call events no engine could take yet; the next UI engine gets them. */
        private val pendingCallEvents: MutableList<Map<String, Any?>> = mutableListOf()

        /** Accept intents already acted on (an Activity can be re-created with the same intent). */
        private val handledAcceptKeys = mutableSetOf<String>()

        /** Host Flutter Activity is in the resumed lifecycle state (not home / recents). */
        private var hostActivityResumed = false

        private var activityLifecycleRegistered = false

        /** [Application] that registered [activityLifecycleCallbacks]. */
        private var lifecycleHostApp: Application? = null

        private val activityLifecycleCallbacks =
            object : Application.ActivityLifecycleCallbacks {
                override fun onActivityResumed(act: Activity) {
                    if (livePlugins().none { it.activity === act }) return
                    hostActivityResumed = true
                    refreshIncomingNotificationForAllPlugins()
                }

                override fun onActivityPaused(act: Activity) {
                    if (livePlugins().none { it.activity === act }) return
                    hostActivityResumed = false
                    refreshIncomingNotificationForAllPlugins()
                }

                override fun onActivityCreated(activity: Activity, savedInstanceState: android.os.Bundle?) {}
                override fun onActivityStarted(activity: Activity) {}
                override fun onActivityStopped(activity: Activity) {}
                override fun onActivitySaveInstanceState(activity: Activity, outState: android.os.Bundle) {}
                override fun onActivityDestroyed(activity: Activity) {}
            }

        private fun refreshIncomingNotificationForAllPlugins() {
            if (ringingCallId == null) return
            // Full-screen Dart incoming while the app is visible — no heads-up.
            // When the user leaves the app, [useInAppIncomingNotification] is false
            // and we post the notification from onActivityPaused.
            if (inAppIncomingUi && useInAppIncomingNotification()) return
            for (plugin in livePlugins()) {
                plugin.refreshIncomingNotificationIfRinging()
            }
        }

        private fun ensureActivityLifecycleCallbacks(app: Application) {
            if (activityLifecycleRegistered) return
            app.registerActivityLifecycleCallbacks(activityLifecycleCallbacks)
            lifecycleHostApp = app
            activityLifecycleRegistered = true
        }

        private fun teardownActivityLifecycleCallbacksIfIdle() {
            if (activityLifecycleRegistered && livePlugins().isEmpty()) {
                lifecycleHostApp?.unregisterActivityLifecycleCallbacks(activityLifecycleCallbacks)
                lifecycleHostApp = null
                activityLifecycleRegistered = false
                hostActivityResumed = false
            }
        }

        /**
         * True when Dart shows [IsometrikIncomingCallPage] and the host Activity is
         * actually visible. On some OEMs the process stays "foreground" on the home
         * screen — then we must still post a heads-up / full-screen call notification.
         */
        private fun useInAppIncomingNotification(): Boolean {
            if (!inAppIncomingUi) return false
            if (!hostActivityResumed) return false
            val act = livePlugins().firstOrNull { it.activity != null }?.activity
            if (act != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.JELLY_BEAN_MR1) {
                if (!act.hasWindowFocus()) return false
            }
            return isAppInForeground()
        }

        // endregion

        private fun livePlugins(): List<IsometrikFlutterCallPlugin> {
            plugins.removeAll { it.get() == null }
            return plugins.mapNotNull { it.get() }
        }

        /** The app has a visible, resumed Activity (not locked, not in the background). */
        private fun isAppInForeground(): Boolean = try {
            val info = ActivityManager.RunningAppProcessInfo()
            ActivityManager.getMyMemoryState(info)
            info.importance == ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
        } catch (_: Throwable) {
            false
        }

        /**
         * With `androidShowCallOverLockScreen`: Activities show over the lock screen
         * and wake the screen while a call rings or is live, and stop when it ends.
         */
        private fun syncLockScreen() {
            val show = showCallOverLockScreen && (ringingCallId != null || activeCallId != null)
            for (plugin in livePlugins()) plugin.activity?.let { applyLockScreen(it, show) }
        }

        private fun applyLockScreen(activity: Activity, show: Boolean) {
            if (!show && !lockScreenApplied.contains(activity.hashCode())) return
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                    activity.setShowWhenLocked(show)
                    activity.setTurnScreenOn(show)
                } else {
                    @Suppress("DEPRECATION")
                    val flags = WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                        WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
                    if (show) activity.window.addFlags(flags) else activity.window.clearFlags(flags)
                }
                if (show) lockScreenApplied.add(activity.hashCode()) else lockScreenApplied.remove(activity.hashCode())
            } catch (t: Throwable) {
                Log.w(logTag, "Could not change lock-screen visibility", t)
            }
        }

        /** Activities this plugin made visible over the lock screen (only those are reset). */
        private val lockScreenApplied = mutableSetOf<Int>()

        private fun pickPlugin(uiOnly: Boolean): IsometrikFlutterCallPlugin? {
            val live = livePlugins()
            val index = IsometrikEngineRouter.pick(
                live.map { IsometrikEngineRouter.Engine(it.activity != null, it.eventSink != null) },
                uiOnly,
            )
            return if (index >= 0) live[index] else null
        }

        /**
         * A call event the user (notification buttons) or a timer caused, not a Dart
         * call: goes to the UI engine, else to an engine whose Dart side listens (the
         * FCM background isolate), else waits for the next UI engine.
         * [uiOnly]: answering opens the call screen, so only the UI engine takes it.
         *
         * @return the engine that got it, or null when it is held.
         */
        private fun routeCallEvent(
            type: String,
            payload: Map<String, Any?>,
            uiOnly: Boolean = false,
        ): IsometrikFlutterCallPlugin? {
            val event = mapOf("type" to type, "payload" to payload)
            val target = pickPlugin(uiOnly)
            if (target != null) {
                target.emitEvent(event)
            } else {
                if (pendingCallEvents.size >= maxPendingEvents) pendingCallEvents.removeAt(0)
                pendingCallEvents.add(event)
            }
            return target
        }

        /** Tells listening engines other than [except] that [callId] stopped ringing. */
        private fun notifyRingClosed(callId: String, outcome: String, except: IsometrikFlutterCallPlugin?) {
            for (plugin in livePlugins()) {
                if (plugin === except || plugin.eventSink == null) continue
                plugin.emitEvent(
                    mapOf(
                        "type" to "incomingCallClosed",
                        "payload" to mapOf("callId" to callId, "outcome" to outcome),
                    )
                )
            }
        }

        /**
         * Lets an engine's Dart side take over the ringing call another engine
         * reported (the FCM background isolate rang it; the app's UI isolate must
         * know, so the caller hanging up or Decline update it too). Same shape as
         * the iOS PushKit event, with the native UI already shown.
         */
        private fun adoptionEvent(callId: String): Map<String, Any?> = mapOf(
            "type" to "incomingVoipPush",
            "payload" to mapOf(
                "payload" to incomingMetadata + mapOf("meetingId" to callId, "callId" to callId),
                "callId" to callId,
                "callerName" to incomingCallerName,
                "hasVideo" to incomingHasVideo,
                "nativeCallKitReported" to true,
            ),
        )

        private fun cancelScheduledHangup() {
            val runnable = hangupRunnable ?: return
            mainHandler.removeCallbacks(runnable)
            hangupRunnable = null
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

        private fun stopIncomingVibration() {
            try {
                incomingVibrator?.cancel()
            } catch (_: Throwable) {
                // Ignore device-specific vibrator errors.
            } finally {
                incomingVibrator = null
            }
        }

        private fun acquireIncomingWakeLock(context: Context) {
            if (incomingWakeLock?.isHeld == true) return
            try {
                val pm = context.getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return
                @Suppress("DEPRECATION")
                val lock = pm.newWakeLock(
                    PowerManager.SCREEN_BRIGHT_WAKE_LOCK or
                        PowerManager.ACQUIRE_CAUSES_WAKEUP or
                        PowerManager.ON_AFTER_RELEASE,
                    "isometrik:incoming_call",
                )
                lock.acquire(60_000L)
                incomingWakeLock = lock
            } catch (t: Throwable) {
                Log.w(logTag, "Could not wake the screen for an incoming call", t)
            }
        }

        private fun releaseIncomingWakeLock() {
            try {
                incomingWakeLock?.let { if (it.isHeld) it.release() }
            } catch (_: Throwable) {
            } finally {
                incomingWakeLock = null
            }
        }

        private fun cancelIncomingCallNotification(context: Context) {
            try {
                NotificationManagerCompat.from(context).cancel(incomingNotificationId)
            } catch (_: Throwable) {
            }
        }

        /** A new token for this ring's Accept intent; only our PendingIntent carries it. */
        private fun newAcceptToken(context: Context): String {
            val token = java.util.UUID.randomUUID().toString()
            context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
                .edit().putString(acceptTokenKey, token).apply()
            return token
        }

        private fun acceptToken(context: Context): String? =
            context.getSharedPreferences(prefsName, Context.MODE_PRIVATE).getString(acceptTokenKey, null)

        private fun clearAcceptToken(context: Context) {
            context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
                .edit().remove(acceptTokenKey).apply()
        }

        /** Silences [callId] (or whatever rings) and forgets it as ringing. No events. */
        private fun clearRinging(context: Context?, callId: String?) {
            cancelIncomingNotificationUpgrade()
            cancelScheduledHangup()
            stopIncomingRingtone()
            releaseIncomingWakeLock()
            context?.let {
                IsometrikIncomingCallService.stop(it)
                cancelIncomingCallNotification(it)
            }
            if (callId == null || callId == ringingCallId) {
                ringingCallId = null
                ringReporterRef = null
                // No ringing call: no Accept may act any more.
                context?.let { clearAcceptToken(it) }
            }
            if (callId != null) {
                context?.let { clearPersistedIncomingMetadata(it, callId) }
            }
            syncLockScreen()
        }

        private fun persistIncomingMetadata(
            context: Context,
            callId: String,
            metadata: Map<String, Any?>,
        ) {
            val json = mapToJsonString(metadata) ?: return
            context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
                .edit()
                .putString("$pendingIncomingMetadataPrefix$callId", json)
                .apply()
        }

        private fun loadPersistedIncomingMetadata(
            context: Context,
            callId: String,
        ): Map<String, Any?> {
            val raw = context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
                .getString("$pendingIncomingMetadataPrefix$callId", null)
                ?: return emptyMap()
            return jsonStringToMap(raw)
        }

        private fun clearPersistedIncomingMetadata(context: Context, callId: String) {
            context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
                .edit()
                .remove("$pendingIncomingMetadataPrefix$callId")
                .apply()
        }

        private fun mapToJsonString(map: Map<String, Any?>): String? = try {
            jsonMap(map).toString()
        } catch (t: Throwable) {
            Log.w(logTag, "mapToJsonString failed", t)
            null
        }

        private fun jsonMap(map: Map<*, *>): JSONObject {
            val o = JSONObject()
            for ((k, v) in map) {
                if (k != null) o.put(k.toString(), jsonCompatible(v))
            }
            return o
        }

        private fun jsonCompatible(v: Any?): Any? = when (v) {
            null -> JSONObject.NULL
            is Map<*, *> -> jsonMap(v)
            is List<*> -> JSONArray().also { arr ->
                for (item in v) arr.put(jsonCompatible(item))
            }
            else -> v
        }

        private fun jsonStringToMap(json: String): Map<String, Any?> = try {
            jsonObjectToMap(JSONObject(json))
        } catch (_: Throwable) {
            emptyMap()
        }

        private fun jsonObjectToMap(obj: JSONObject): Map<String, Any?> {
            val out = linkedMapOf<String, Any?>()
            val keys = obj.keys()
            while (keys.hasNext()) {
                val k = keys.next()
                out[k] = jsonValue(obj.get(k))
            }
            return out
        }

        private fun jsonValue(v: Any?): Any? = when (v) {
            null, JSONObject.NULL -> null
            is JSONObject -> jsonObjectToMap(v)
            is JSONArray -> List(v.length()) { i -> jsonValue(v.get(i)) }
            else -> v
        }

        /** Value Android returned for every device on some 2.2 builds; never an identity. */
        private const val brokenAndroidId = "9774d56d682e549c"

        /**
         * `Settings.Secure.ANDROID_ID`: unique per device, user and app signing key,
         * kept across reinstalls (Android 8+), not copied by backup / restore.
         * Null when the platform has none.
         */
        @android.annotation.SuppressLint("HardwareIds")
        internal fun readAndroidId(context: Context): String? = try {
            android.provider.Settings.Secure
                .getString(context.contentResolver, android.provider.Settings.Secure.ANDROID_ID)
                ?.trim()
                ?.takeIf { it.isNotEmpty() && !it.equals(brokenAndroidId, ignoreCase = true) }
        } catch (t: Throwable) {
            Log.w(logTag, "ANDROID_ID unavailable", t)
            null
        }

        /**
         * Answer: silence the call and hand it to the UI engine, now or as soon as
         * the app has one. [callId] comes from the notification intent, so this also
         * works when the process was restarted and lost the ringing state.
         */
        private fun answerIncoming(
            context: Context,
            callId: String?,
            callerName: String?,
            hasVideo: Boolean?,
        ) {
            val id = callId?.takeIf { it.isNotBlank() } ?: ringingCallId ?: activeCallId ?: return
            val known = id == ringingCallId || id == activeCallId
            val restoredMetadata =
                if (known) incomingMetadata
                else loadPersistedIncomingMetadata(context, id)
            val payload = mapOf(
                "callId" to id,
                "meetingId" to id,
                "metadata" to restoredMetadata,
                "callerName" to (callerName ?: incomingCallerName.takeIf { known }),
                "hasVideo" to (hasVideo ?: (known && incomingHasVideo)),
            )
            clearRinging(context, id)
            activeCallId = id
            outgoingCallId = null
            // The audio mode is left to flutter_webrtc's AudioSwitch, which sets
            // MODE_IN_COMMUNICATION when LiveKit opens the microphone and restores
            // the mode it found when the call ends. Setting it here first made
            // AudioSwitch save MODE_IN_COMMUNICATION as the mode to restore, so the
            // phone stayed in call mode after every answered call (media on the
            // earpiece, volume keys on call volume, next call's routing off).
            Log.d(logTag, "Answered $id")
            val receiver = routeCallEvent("callAnswered", payload, uiOnly = true)
            notifyRingClosed(id, "answered", except = receiver)
            syncLockScreen()
        }

        private fun declineIncoming(context: Context, callId: String?) {
            val id = callId?.takeIf { it.isNotBlank() } ?: ringingCallId ?: activeCallId
            clearRinging(context, id)
            if (id == null) return
            val receiver = routeCallEvent(
                "callEnded",
                mapOf("callId" to id, "meetingId" to id, "reason" to "local"),
            )
            notifyRingClosed(id, "declined", except = receiver)
            if (activeCallId == id) {
                activeCallId = null
                outgoingCallId = null
            }
            syncLockScreen()
        }

        /** Notification buttons (broadcast) and the ongoing call's Hang up. Works with no engine attached. */
        internal fun dispatchIncomingAction(context: Context, intent: Intent?) {
            val action = intent?.action
            val decision = intent?.getStringExtra(extraDecision)
            Log.d(logTag, "Incoming action raw: action=$action decision=$decision")
            try {
                when {
                    action == IsometrikOngoingCallService.ACTION_HANG_UP -> {
                        val owner = ongoingServiceOwnerRef?.get() ?: pickPlugin(uiOnly = false)
                        if (owner == null) {
                            // No engine left to end the call: at least drop the ongoing notification.
                            IsometrikOngoingCallService.stop(context)
                            return
                        }
                        owner.sendEvent(
                            "ongoingCallHangUp",
                            mapOf("callId" to intent.getStringExtra(IsometrikOngoingCallService.EXTRA_CALL_ID)),
                        )
                    }

                    decision == decisionAccept || action == actionAccept -> {
                        // Broadcast Accept from a notification posted by an older version.
                        answerIncoming(
                            context,
                            intent.getStringExtra(extraCallId),
                            intent.getStringExtra(extraCallerName),
                            null,
                        )
                        launchApp(context)
                    }

                    decision == decisionReject || action == actionReject ->
                        declineIncoming(context, intent.getStringExtra(extraCallId))
                }
            } catch (t: Throwable) {
                Log.e(logTag, "Failed to handle incoming notification action", t)
            }
        }

        private fun launchApp(context: Context) {
            val launchIntent = context.packageManager.getLaunchIntentForPackage(context.packageName) ?: return
            launchIntent.addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP
            )
            try {
                context.startActivity(launchIntent)
            } catch (t: Throwable) {
                Log.w(logTag, "Could not open the app", t)
            }
        }
    }

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        applicationContext = flutterPluginBinding.applicationContext
        (flutterPluginBinding.applicationContext as? Application)?.let {
            ensureActivityLifecycleCallbacks(it)
        }
        channel = MethodChannel(flutterPluginBinding.binaryMessenger, "isometrik_flutter_call")
        eventChannel =
            EventChannel(flutterPluginBinding.binaryMessenger, "isometrik_flutter_call/events")
        channel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
        plugins.removeAll { it.get() == null || it.get() === this }
        plugins.add(WeakReference(this))
        registerAudioRouteObservers()
    }

    override fun onMethodCall(
        call: MethodCall,
        result: Result
    ) {
        when (call.method) {
            "initialize" -> {
                configuredIncomingRingtoneUri = call.argument<String>("androidIncomingRingtoneUri")?.trim()
                showCallOverLockScreen = call.argument<Boolean>("androidShowCallOverLockScreen") ?: false
                IsometrikNativeStrings.update(call.argument<Any?>("strings"))
                syncLockScreen()
                result.success(null)
            }
            "updateUserSession" -> result.success(null)
            "registerForVoipPushes" -> result.success(null)
            "unregisterVoipToken" -> result.success(null)
            "reportIncomingCall" -> handleReportIncomingCall(call, result)
            "answerIncomingCall" -> {
                val context = applicationContext ?: activity
                val callId = call.argument<String>("callId")?.takeIf { it.isNotBlank() }
                if (context == null || callId == null || (callId != ringingCallId && callId != activeCallId)) {
                    // Not the call ringing here: Dart answers it itself.
                    result.success(false)
                } else {
                    answerIncoming(context, callId, null, null)
                    result.success(true)
                }
            }
            "setInAppIncomingUi" -> {
                inAppIncomingUi = call.argument<Boolean>("enabled") ?: false
                val context = applicationContext
                if (context != null && ringingCallId != null && inAppIncomingUi) {
                    cancelIncomingNotificationUpgrade()
                    IsometrikIncomingCallService.stop(context)
                    NotificationManagerCompat.from(context).cancel(incomingNotificationId)
                }
                result.success(null)
            }
            "startOutgoingCall" -> handleStartOutgoingCall(call, result)
            "endCurrentCall" -> handleEndCurrentCall(call, result)
            "startCallTone" -> {
                val tone = call.argument<String>("tone").orEmpty()
                val speaker = call.argument<Boolean>("speaker") ?: false
                val callAudioActive = audioManager()?.mode == AudioManager.MODE_IN_COMMUNICATION
                if (IsometrikCallTonePlayer.play(tone, speaker, callAudioActive)) {
                    toneOwnerRef = WeakReference(this)
                    result.success(null)
                } else {
                    result.error("invalid_args", "unknown tone '$tone'", null)
                }
            }
            "stopCallTone" -> {
                // `restoreAudioMode` is iOS-only: tones never change the Android audio mode.
                IsometrikCallTonePlayer.stop()
                toneOwnerRef = null
                result.success(null)
            }
            "startOngoingCallService" -> {
                val context = applicationContext
                if (context != null) {
                    ongoingServiceOwnerRef = WeakReference(this)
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
                ongoingServiceOwnerRef = null
                result.success(null)
            }
            "setMute" -> handleSetMute(call, result)
            "enterCallAudioMode" -> {
                val speaker = call.argument<Boolean>("speaker") ?: false
                enterCallAudioMode(speaker)
                result.success(null)
            }
            "setSpeaker" -> handleSetSpeaker(call, result)
            "getAudioRoutes" -> result.success(buildAudioRoutes())
            "setAudioRoute" -> handleSetAudioRoute(call, result)
            "reportOutgoingCallConnected" -> handleReportOutgoingCallConnected(result)
            "scheduleHangup" -> handleScheduleHangup(call, result)
            "cancelScheduledHangup" -> {
                cancelScheduledHangup()
                result.success(null)
            }

            "canMakeOutgoingCall" -> {
                result.success(true)
            }

            "getAndroidId" -> {
                val context = applicationContext ?: activity
                result.success(context?.let { readAndroidId(it) })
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
        val rawMetadata = normalizeMetadata(call.argument<Any?>("metadata"))
        // Dart's FCM path passes the no-answer time here, so a later report of the
        // same call (MQTT, another engine) cannot restart the timer.
        val ringSeconds = (rawMetadata[ringSecondsKey] as? Number)?.toDouble()
            ?.takeIf { it > 0 } ?: fallbackRingSeconds
        val metadata = rawMetadata - ringSecondsKey
        val incomingDisplayName = resolveIncomingDisplayName(callerName, metadata)
        val reported = mapOf(
            "callId" to callId,
            "callerName" to incomingDisplayName,
            "hasVideo" to hasVideo,
            "metadata" to metadata
        )
        if (ringingCallId == callId) {
            // Already ringing (FCM and MQTT both reported it, or another engine did):
            // never restart the ringtone or re-post the notification.
            if (ringReporterRef?.get() == null) ringReporterRef = WeakReference(this)
            sendEvent("incomingCallReported", reported)
            result.success(mapOf("alreadyRinging" to true))
            return
        }
        activeCallId = callId
        outgoingCallId = null
        ringingCallId = callId
        ringReporterRef = WeakReference(this)
        incomingCallerName = incomingDisplayName
        incomingHasVideo = hasVideo
        incomingMetadata = metadata + mapOf("meetingId" to callId)
        applicationContext?.let { ctx ->
            newAcceptToken(ctx)
            persistIncomingMetadata(ctx, callId, incomingMetadata)
        }
        startIncomingRingtone()
        applicationContext?.let { acquireIncomingWakeLock(it) }
        showIncomingCallNotificationOrRequestPermission()
        syncLockScreen()
        // Safety net unless given: Dart normally replaces it with the configured time.
        scheduleHangup(ringSeconds)
        sendEvent("incomingCallReported", reported)
        // The app's UI engine (if another engine rang the call) takes it over in Dart.
        for (plugin in livePlugins()) {
            if (plugin !== this && plugin.activity != null) plugin.emitEvent(adoptionEvent(callId))
        }
        result.success(mapOf("alreadyRinging" to false))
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
        clearRinging(applicationContext, null) // also syncs the lock screen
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
        val wasRinging = current != null && current == ringingCallId
        clearRinging(applicationContext, current)
        if (current != null) {
            sendEvent(
                "callEnded",
                mapOf("callId" to current, "meetingId" to current, "reason" to reason)
            )
            // Other engines that know the ringing call (UI / FCM isolate) update too.
            if (wasRinging) notifyRingClosed(current, reason, except = this)
        }
        activeCallId = null
        outgoingCallId = null
        syncLockScreen()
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

    /**
     * Sends call audio to [routeId] (from [buildAudioRoutes]).
     *
     * Dart first sets LiveKit's speaker preference; LiveKit's AudioSwitch then picks a device by
     * its priority list (Bluetooth > wired > earpiece / speaker). This pins the exact pick on top,
     * e.g. the earpiece while Bluetooth is connected. The loudspeaker needs no pin: Dart forces it.
     */
    private fun handleSetAudioRoute(call: MethodCall, result: Result) {
        val routeId = call.argument<String>("routeId")?.trim().orEmpty()
        if (routeId.isEmpty()) {
            result.error("invalid_args", "routeId is required", null)
            return
        }
        clearPinnedAudioRoute()
        if (routeId == "speaker") {
            result.success(null)
            return
        }
        if (!applyAudioRoute(routeId)) {
            result.error("route_unavailable", "Audio route $routeId is not available", null)
            return
        }
        // AudioSwitch re-picks on its own thread right after the Dart preference call.
        pinnedAudioRouteId = routeId
        mainHandler.postDelayed(repinAudioRouteRunnable, 350)
        scheduleAudioRoutesEmit()
        result.success(null)
    }

    private fun clearPinnedAudioRoute() {
        mainHandler.removeCallbacks(repinAudioRouteRunnable)
        pinnedAudioRouteId = null
    }

    @Suppress("DEPRECATION")
    private fun applyAudioRoute(routeId: String): Boolean {
        val am = audioManager() ?: return false
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val device = am.availableCommunicationDevices
                    .firstOrNull { routeIdForDeviceType(it.type) == routeId } ?: return false
                am.communicationDevice?.id == device.id || am.setCommunicationDevice(device)
            } else {
                val present = am.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                    .any { routeIdForDeviceType(it.type) == routeId }
                if (!present) return false
                am.isSpeakerphoneOn = false
                if (routeId == "bluetooth") {
                    am.startBluetoothSco()
                    am.isBluetoothScoOn = true
                } else if (am.isBluetoothScoOn) {
                    am.stopBluetoothSco()
                    am.isBluetoothScoOn = false
                }
                true
            }
        } catch (t: Throwable) {
            Log.w(logTag, "setAudioRoute($routeId) failed", t)
            false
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
        clearPinnedAudioRoute()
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

    /**
     * After an incoming ringtone, put the phone in communication mode so remote
     * call audio can play. Called only after LiveKit has started, so AudioSwitch
     * has already saved the mode to restore. Routing stays with LiveKit and
     * [handleSetAudioRoute]: a headset or Bluetooth device is left selected.
     */
    private fun enterCallAudioMode(speaker: Boolean) {
        val am = audioManager() ?: return
        try {
            am.mode = AudioManager.MODE_IN_COMMUNICATION
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val devices = am.availableCommunicationDevices
                val headset = devices.firstOrNull {
                    val id = routeIdForDeviceType(it.type)
                    id == "bluetooth" || id == "wired-headset"
                }
                val current = am.communicationDevice
                val currentRoute = current?.let { routeIdForDeviceType(it.type) }
                val target = when {
                    currentRoute == "bluetooth" || currentRoute == "wired-headset" -> current
                    headset != null && !speaker -> headset
                    speaker -> devices.firstOrNull {
                        it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                    }
                    else -> devices.firstOrNull {
                        it.type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
                    }
                }
                if (target != null && current?.id != target.id) {
                    am.setCommunicationDevice(target)
                }
            } else if (speaker) {
                @Suppress("DEPRECATION")
                am.isSpeakerphoneOn = true
            }
        } catch (t: Throwable) {
            Log.w(logTag, "enterCallAudioMode failed", t)
        }
    }

    private fun handleSetSpeaker(call: MethodCall, result: Result) {
        val isSpeakerOn = call.argument<Boolean>("isSpeakerOn") ?: false
        // A plain speaker / earpiece toggle replaces any route picked from the menu.
        clearPinnedAudioRoute()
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
        val context = applicationContext
        val runnable = Runnable {
            hangupRunnable = null
            val callId = activeCallId
            val wasRinging = callId != null && callId == ringingCallId
            clearRinging(context, callId)
            // Routed, not sent to this engine: the engine that rang the call (e.g. the
            // FCM background one) may be gone, and the UI engine should know first.
            routeCallEvent("scheduledHangupFired", emptyMap())
            if (callId != null) {
                val receiver = routeCallEvent(
                    "callEnded",
                    mapOf("callId" to callId, "meetingId" to callId, "reason" to "unanswered")
                )
                if (wasRinging) notifyRingClosed(callId, "unanswered", except = receiver)
            }
            activeCallId = null
            outgoingCallId = null
            syncLockScreen()
        }
        hangupRunnable = runnable
        mainHandler.postDelayed(runnable, (seconds * 1000).toLong())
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

    private fun refreshIncomingNotificationIfRinging() {
        if (ringingCallId == null) return
        showIncomingCallNotification()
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
        val inApp = useInAppIncomingNotification()
        if (!inApp) logIncomingAlertLimits(context)

        val openPendingIntent = createOpenIncomingPendingIntent(context, callId)
        val acceptPendingIntent =
            createAcceptPendingIntent(context, callId) ?: openPendingIntent
        if (acceptPendingIntent == null || openPendingIntent == null) {
            Log.w(logTag, "No accept/open PendingIntent for incoming $callId")
            return
        }

        try {
            if (inApp) {
                IsometrikIncomingCallService.stop(context)
                NotificationManagerCompat.from(context).cancel(incomingNotificationId)
                Log.d(logTag, "Incoming in-app UI for $callId — notification suppressed")
                return
            }

            // CallStyle (API 31+) requires an active incoming FGS or a full-screen intent.
            // Start the FGS with a non-CallStyle notification, then upgrade when allowed.
            val base =
                buildIncomingCallNotification(context, callId, useCallStyle = false, inApp = false)
            if (!IsometrikIncomingCallService.start(context, base)) {
                NotificationManagerCompat.from(context).notify(incomingNotificationId, base)
                Log.d(logTag, "Incoming notification only (FGS start failed) for $callId")
                return
            }
            val seq = incomingNotificationSeq
            val upgradeRunnable = Runnable {
                pendingIncomingNotificationUpgrade = null
                if (seq != incomingNotificationSeq) return@Runnable
                if (callId != ringingCallId) return@Runnable
                if (inAppIncomingUi) return@Runnable
                if (!IsometrikIncomingCallService.isForeground) {
                    NotificationManagerCompat.from(context).notify(incomingNotificationId, base)
                    Log.w(
                        logTag,
                        "Incoming FGS not foreground yet; posted notification for $callId",
                    )
                    return@Runnable
                }
                Log.d(logTag, "Incoming foreground service active for $callId")
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    try {
                        val styled =
                            buildIncomingCallNotification(
                                context,
                                callId,
                                useCallStyle = true,
                                inApp = false,
                            )
                        NotificationManagerCompat.from(context)
                            .notify(incomingNotificationId, styled)
                        Log.d(logTag, "Incoming CallStyle notification posted for $callId")
                    } catch (e: Throwable) {
                        Log.w(
                            logTag,
                            "CallStyle notify failed for $callId; keeping FGS base notification",
                            e,
                        )
                    }
                }
            }
            pendingIncomingNotificationUpgrade = upgradeRunnable
            mainHandler.post(upgradeRunnable)
        } catch (e: Throwable) {
            Log.e(logTag, "Failed to post incoming notification", e)
        }
    }

    private fun buildIncomingCallNotification(
        context: Context,
        callId: String,
        useCallStyle: Boolean,
        inApp: Boolean,
    ): Notification {
        val openPendingIntent = createOpenIncomingPendingIntent(context, callId)
        val acceptPendingIntent =
            createAcceptPendingIntent(context, callId) ?: openPendingIntent
        if (acceptPendingIntent == null || openPendingIntent == null) {
            throw IllegalStateException("No accept/open PendingIntent for incoming $callId")
        }

        val rejectIntent =
            Intent(context, IsometrikIncomingActionReceiver::class.java)
                .setAction(actionReject)
                .setData(Uri.parse("isometrik://incoming/$callId/reject"))
                .putExtra(extraDecision, decisionReject)
                .putExtra(extraCallId, callId)
        val rejectPendingIntent =
            PendingIntent.getBroadcast(
                context,
                2001 + (callId.hashCode().absoluteValue % 900),
                rejectIntent,
                PendingIntent.FLAG_CANCEL_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

        val strings = IsometrikNativeStrings
        val callKind = if (incomingHasVideo) strings.incomingVideoCall else strings.incomingAudioCall
        val caller = incomingCallerName ?: callKind

        val builder =
            NotificationCompat.Builder(context, notificationChannelId)
                .setSmallIcon(android.R.drawable.sym_call_incoming)
                .setContentTitle(callKind)
                .setContentText(caller)
                .setPriority(NotificationCompat.PRIORITY_MAX)
                .setCategory(NotificationCompat.CATEGORY_CALL)
                .setOngoing(true)
                .setAutoCancel(false)
                .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
                .setOnlyAlertOnce(false)
                .setContentIntent(openPendingIntent)

        if (inApp) {
            builder.setSilent(true)
        } else {
            builder.setFullScreenIntent(openPendingIntent, true)
            builder.setSilent(false)
            builder.setDefaults(0)
            builder.setVibrate(longArrayOf(0, 400, 200, 400))
            builder.setSound(null)
        }

        if (
            useCallStyle &&
                !inApp &&
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                IsometrikIncomingCallService.isForeground
        ) {
            val callerPerson =
                Person.Builder()
                    .setName(caller)
                    .setImportant(true)
                    .build()
            builder.setStyle(
                NotificationCompat.CallStyle.forIncomingCall(
                    callerPerson,
                    rejectPendingIntent,
                    acceptPendingIntent,
                ),
            )
        } else {
            builder.addAction(
                NotificationCompat.Action(
                    android.R.drawable.ic_menu_close_clear_cancel,
                    strings.decline,
                    rejectPendingIntent,
                ),
            )
            builder.addAction(
                NotificationCompat.Action(
                    android.R.drawable.ic_menu_call,
                    strings.accept,
                    acceptPendingIntent,
                ),
            )
        }
        return builder.build()
    }

    /**
     * Logs the device settings that turn a ringing call into a plain heads-up, or
     * hide it: notifications off, the incoming channel lowered by the user, or (Android
     * 14+) full-screen intents not allowed, so a locked phone only shows a notification.
     */
    private fun logIncomingAlertLimits(context: Context) {
        try {
            if (!NotificationManagerCompat.from(context).areNotificationsEnabled()) {
                Log.w(logTag, "Notifications are off for this app: incoming calls cannot ring visibly")
            }
            val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val importance = manager.getNotificationChannel(notificationChannelId)?.importance
                if (importance != null && importance < NotificationManager.IMPORTANCE_HIGH) {
                    Log.w(logTag, "Incoming-call channel importance is $importance: no heads-up")
                }
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE &&
                !manager.canUseFullScreenIntent()
            ) {
                Log.w(
                    logTag,
                    "Full-screen intents not allowed (Android 14+): a locked phone shows the call " +
                        "as a notification only. Settings > Apps > Special app access > Full screen intents.",
                )
            }
        } catch (t: Throwable) {
            Log.w(logTag, "Could not read notification settings", t)
        }
    }

    private fun createAcceptPendingIntent(context: Context, callId: String): PendingIntent? {
        val intent = context.packageManager.getLaunchIntentForPackage(context.packageName) ?: return null
        intent.action = actionAccept
        intent.addFlags(
            Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
        )
        intent.putExtra(extraCallId, callId)
        intent.putExtra(extraCallerName, incomingCallerName)
        intent.putExtra(extraHasVideo, incomingHasVideo)
        intent.putExtra(extraPostedAt, System.currentTimeMillis())
        // Proves the intent came from this notification (FLAG_IMMUTABLE: nobody
        // can change it, and other apps cannot read it).
        intent.putExtra(extraAcceptToken, acceptToken(context) ?: newAcceptToken(context))
        return PendingIntent.getActivity(
            context,
            101 + (callId.hashCode().absoluteValue % 900),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun createOpenIncomingPendingIntent(context: Context, callId: String): PendingIntent? {
        val launchIntent = context.packageManager.getLaunchIntentForPackage(context.packageName) ?: return null
        launchIntent.action = actionOpenIncoming
        launchIntent.addFlags(
            Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
        )
        launchIntent.putExtra(extraCallId, callId)
        launchIntent.putExtra(extraPostedAt, System.currentTimeMillis())
        return PendingIntent.getActivity(
            context,
            103 + (callId.hashCode().absoluteValue % 900),
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun cancelIncomingCallNotification() {
        applicationContext?.let { cancelIncomingCallNotification(it) }
    }

    private fun ensureIncomingChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        val existing = manager.getNotificationChannel(notificationChannelId)
        // Recreate once when an older build used channel sound (double ring).
        if (existing != null) {
            val okSound = existing.sound == null
            val okImportance = existing.importance >= NotificationManager.IMPORTANCE_HIGH
            if (okSound && okImportance) return
            manager.deleteNotificationChannel(notificationChannelId)
        }

        val channel = NotificationChannel(
            notificationChannelId,
            IsometrikNativeStrings.incomingCallsChannelName,
            NotificationManager.IMPORTANCE_HIGH
        ).apply {
            lockscreenVisibility = android.app.Notification.VISIBILITY_PUBLIC
            setShowBadge(false)
            enableVibration(true)
            // Ring audio comes from [startIncomingRingtone], not the channel.
            setSound(null, null)
        }
        manager.createNotificationChannel(channel)
    }

    private fun sendEvent(type: String, payload: Map<String, Any?>) {
        emitEvent(mapOf("type" to type, "payload" to payload))
    }

    /** To this engine's Dart side; held until it listens. */
    private fun emitEvent(event: Map<String, Any?>) {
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
        plugins.removeAll { it.get() == null || it.get() === this }
        teardownActivityLifecycleCallbacksIfIdle()
        // Only what this engine owns stops: a background engine (FCM, WorkManager)
        // going away must not end the call the app's UI engine runs.
        if (toneOwnerRef?.get() === this) {
            IsometrikCallTonePlayer.stop()
            toneOwnerRef = null
        }
        if (ongoingServiceOwnerRef?.get() === this) {
            // The engine runs the call; without it the ongoing notification would lie.
            applicationContext?.let { IsometrikOngoingCallService.stop(it) }
            ongoingServiceOwnerRef = null
        }
        if (ringReporterRef?.get() === this) ringReporterRef = null
        // A ringing call keeps ringing (its no-answer timer still ends it); Accept
        // opens the app and Decline is held for the next engine. An outgoing call
        // has nobody left to run it.
        if (livePlugins().isEmpty() && outgoingCallId != null && outgoingCallId == activeCallId) {
            cancelScheduledHangup()
            activeCallId = null
            outgoingCallId = null
        }
        unregisterAudioRouteObservers()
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
        bindActivity(binding)
        // This engine shows the app now. It takes the call events held while no UI
        // engine ran (Accept from a killed app, Decline while in the background) ...
        val held = pendingCallEvents.toList()
        pendingCallEvents.clear()
        held.forEach { emitEvent(it) }
        // ... a call another engine is ringing (FCM background isolate) ...
        val ringing = ringingCallId
        if (ringing != null && ringReporterRef?.get() !== this) emitEvent(adoptionEvent(ringing))
        // ... and the Accept that opened it.
        handleAcceptIntent(binding.activity.intent)
        handleOpenIncomingIntent(binding.activity.intent)
    }

    private fun bindActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        activityBinding = binding
        binding.addRequestPermissionsResultListener(this)
        binding.addOnNewIntentListener(this)
        syncLockScreen()
    }

    private fun unbindActivity() {
        activityBinding?.removeRequestPermissionsResultListener(this)
        activityBinding?.removeOnNewIntentListener(this)
        activityBinding = null
        activity = null
    }

    // The ringtone and the no-answer timer belong to the call, not the Activity:
    // rotating the screen or leaving the app must not silence an incoming call.
    override fun onDetachedFromActivityForConfigChanges() {
        unbindActivity()
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        bindActivity(binding)
    }

    /** Accept or open tapped while the app's Activity already exists. */
    override fun onNewIntent(intent: Intent): Boolean {
        val accepted = handleAcceptIntent(intent)
        val opened = handleOpenIncomingIntent(intent)
        return accepted || opened
    }

    /** Notification tap / full-screen: show the incoming screen, do not Answer. */
    private fun handleOpenIncomingIntent(intent: Intent?): Boolean {
        if (intent?.action != actionOpenIncoming) return false
        val context = applicationContext ?: activity ?: return false
        val callId = intent.getStringExtra(extraCallId)?.takeIf { it.isNotBlank() }
            ?: ringingCallId
            ?: return false
        if (ringingCallId == null) {
            val postedAt = intent.getLongExtra(extraPostedAt, 0L)
            val stale = postedAt > 0L &&
                System.currentTimeMillis() - postedAt > maxAcceptAgeMillis
            val metadata = loadPersistedIncomingMetadata(context, callId)
            if (stale || metadata.isEmpty()) return false
            ringingCallId = callId
            activeCallId = callId
            incomingMetadata = metadata
            incomingCallerName = metadata["callerName"]?.toString() ?: incomingCallerName
            incomingHasVideo = metadata["hasVideo"] as? Boolean ?: incomingHasVideo
            acquireIncomingWakeLock(context)
            startIncomingRingtone()
            showIncomingCallNotification()
            syncLockScreen()
        } else if (incomingMetadata.isEmpty()) {
            incomingMetadata = loadPersistedIncomingMetadata(context, callId)
        }
        emitEvent(adoptionEvent(callId))
        return true
    }

    /** Accept on the incoming notification opened the Activity with this intent. */
    private fun handleAcceptIntent(intent: Intent?): Boolean {
        if (intent?.action != actionAccept) return false
        val context = applicationContext ?: activity ?: return false
        val callId = intent.getStringExtra(extraCallId)?.takeIf { it.isNotBlank() } ?: return false
        val postedAt = intent.getLongExtra(extraPostedAt, 0L)
        val key = "$callId@$postedAt"
        val fresh = IsometrikEngineRouter.isFreshAccept(
            postedAtMillis = postedAt,
            nowMillis = System.currentTimeMillis(),
            launchedFromHistory = intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0,
            alreadyHandled = key in handledAcceptKeys,
            maxAgeMillis = maxAcceptAgeMillis,
            tokenMatches = IsometrikEngineRouter.tokensMatch(
                acceptToken(context),
                intent.getStringExtra(extraAcceptToken),
            ),
        )
        if (!fresh) return false
        handledAcceptKeys.add(key)
        answerIncoming(
            context,
            callId,
            intent.getStringExtra(extraCallerName),
            if (intent.hasExtra(extraHasVideo)) intent.getBooleanExtra(extraHasVideo, false) else null,
        )
        return true
    }

    override fun onDetachedFromActivity() {
        // The permission dialog's answer can no longer arrive; don't leave Dart waiting.
        pendingPermissionResult?.error("no_activity", "Activity detached during permission request", null)
        pendingPermissionResult = null
        unbindActivity()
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
