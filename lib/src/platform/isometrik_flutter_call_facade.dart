import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../isometrik_flutter_call_platform_interface.dart';
import '../configuration/isometrik_call_configuration.dart';
import '../models/audio_route.dart';
import '../models/incoming_call.dart';
import '../utils/isometrik_log.dart';

/// Why the native (CallKit / notification) call ended. iOS maps it to a
/// `CXCallEndedReason`, which decides how the call appears in Recents.
enum IsometrikNativeEndReason {
  /// The user hung up on this device.
  local,

  /// The other side hung up / cancelled (incoming before answer → "missed").
  remoteEnded,

  /// Nobody answered before the no-answer timeout.
  unanswered,

  /// This user answered on another device.
  answeredElsewhere,

  /// This user declined on another device.
  declinedElsewhere,

  /// Setup or network failure.
  failed,
}

/// Call progress tones played natively.
enum IsometrikCallTone {
  /// "Ring… ring…" the caller hears while the callee's phone rings. Loops.
  ringback,

  /// Callee declined. Plays ~3 s.
  busy,

  /// Short tone when the other side hangs up.
  ended,
}

/// Small UI helper for outgoing target (not the same as API `IsometrikDirectoryUser`).
class IsometrikCallDisplayUser {
  const IsometrikCallDisplayUser({
    required this.userId,
    required this.userName,
    this.avatarUrl,
  });

  final String userId;
  final String userName;
  final String? avatarUrl;
}

/// Events emitted by native iOS CallKit/PushKit (and Android no-ops).
///
/// **iOS extras:** `callAudioSessionActivated` (CallKit `didActivate` — native audio
/// coordinator already running; Dart may refresh LiveKit routes), `iosAppBecameActive`
/// (unlock / app resume).
class IsometrikNativeCallEvent {
  const IsometrikNativeCallEvent({required this.type, required this.payload});

  final String type;
  final Map<String, dynamic> payload;

  factory IsometrikNativeCallEvent.fromMap(Map<String, dynamic> map) {
    return IsometrikNativeCallEvent(
      type: map['type'] as String? ?? 'unknown',
      payload: Map<String, dynamic>.from(
        map['payload'] as Map? ?? <String, dynamic>{},
      ),
    );
  }
}

/// Native-only bridge: CallKit / PushKit / audio route (mirrors `ISMCallManager` surface).
///
/// Events on [events] (`type` → `payload`):
/// * `incomingVoipPush`, `incomingCallReported`, `callAnswered`, `callEnded`
///   (`callId`, optional `reason`), `providerReset`
/// * `outgoingCallStarted`, `outgoingCallConnected`, `scheduledHangupFired`
/// * `muteUpdated`, `speakerUpdated`, `audioRoutesChanged`
/// * `voipTokenUpdated`, `voipTokenInvalidated`
/// * `ongoingCallHangUp` (Android notification "Hang up")
/// * iOS: `callAudioSessionActivated`, `iosAppBecameActive`
class IsometrikFlutterCall {
  IsometrikFlutterCall();

  Stream<IsometrikNativeCallEvent>? _sharedEvents;

  Future<void> initialize(IsometrikCallConfiguration configuration) {
    return IsometrikFlutterCallPlatform.instance.initialize(
      configuration.toNativeMap(),
    );
  }

  Future<void> updateUserSession({
    required String userId,
    required String userToken,
  }) {
    return IsometrikFlutterCallPlatform.instance.updateUserSession(
      userId: userId,
      userToken: userToken,
    );
  }

  Future<void> registerForVoipPushes() {
    return IsometrikFlutterCallPlatform.instance.registerForVoipPushes();
  }

  Future<void> unregisterVoipToken() {
    return IsometrikFlutterCallPlatform.instance.unregisterVoipToken();
  }

  Future<void> startOutgoingCall({
    required IsometrikCallDisplayUser callee,
    required String callId,
    bool hasVideo = false,
    Map<String, dynamic>? metadata,
  }) {
    return IsometrikFlutterCallPlatform.instance.startOutgoingCall(
      calleeName: callee.userName,
      callId: callId,
      hasVideo: hasVideo,
      metadata: metadata,
    );
  }

  Future<IsometrikReportIncomingCallResult> reportIncomingCall({
    required String callerName,
    required String callId,
    bool hasVideo = false,
    Map<String, dynamic>? metadata,
  }) {
    return IsometrikFlutterCallPlatform.instance.reportIncomingCall(
      callerName: callerName,
      callId: callId,
      hasVideo: hasVideo,
      metadata: metadata,
    );
  }

  Future<void> endCurrentCall({
    String? callId,
    IsometrikNativeEndReason reason = IsometrikNativeEndReason.local,
  }) {
    return IsometrikFlutterCallPlatform.instance.endCurrentCall(
      callId: callId,
      reason: reason.name,
    );
  }

  /// Plays [tone]. Never throws: a missing tone must not break the call.
  Future<void> startCallTone(IsometrikCallTone tone, {bool speaker = false}) =>
      _bestEffort(
        'startCallTone(${tone.name})',
        () => IsometrikFlutterCallPlatform.instance.startCallTone(
          tone: tone.name,
          speaker: speaker,
        ),
      );

  /// Stops [startCallTone]. See the platform interface for [restoreAudioMode].
  Future<void> stopCallTone({bool restoreAudioMode = false}) => _bestEffort(
    'stopCallTone',
    () => IsometrikFlutterCallPlatform.instance.stopCallTone(
      restoreAudioMode: restoreAudioMode,
    ),
  );

  /// Android "Ongoing call" foreground service (keeps the mic alive in the
  /// background). No-op elsewhere. Never throws.
  Future<void> startOngoingCallService({
    required String title,
    required bool hasVideo,
    DateTime? connectedAt,
    String? callId,
  }) => _bestEffort(
    'startOngoingCallService',
    () => IsometrikFlutterCallPlatform.instance.startOngoingCallService(
      title: title,
      hasVideo: hasVideo,
      connectedAtMillis: connectedAt?.millisecondsSinceEpoch,
      callId: callId,
    ),
  );

  Future<void> stopOngoingCallService() => _bestEffort(
    'stopOngoingCallService',
    IsometrikFlutterCallPlatform.instance.stopOngoingCallService,
  );

  static Future<void> _bestEffort(
    String label,
    Future<void> Function() call,
  ) async {
    try {
      await call();
    } on MissingPluginException {
      return;
    } on UnimplementedError {
      return;
    } on PlatformException catch (e) {
      IsometrikLog.w('NativeBridge', '$label failed', e);
    }
  }

  Future<void> setMute(bool isMuted) {
    return IsometrikFlutterCallPlatform.instance.setMute(isMuted);
  }

  Future<void> setSpeaker(bool isSpeakerOn) {
    return IsometrikFlutterCallPlatform.instance.setSpeaker(isSpeakerOn);
  }

  /// Android only: in-call audio mode after notification / lock-screen accept.
  Future<void> enterCallAudioMode({required bool speaker}) {
    if (defaultTargetPlatform != TargetPlatform.android) {
      return Future.value();
    }
    return _bestEffort(
      'enterCallAudioMode',
      () => IsometrikFlutterCallPlatform.instance.enterCallAudioMode(
        speaker: speaker,
      ),
    );
  }

  /// Audio outputs available now. Empty when the platform can't list them.
  Future<List<IsometrikAudioRoute>> getAudioRoutes() async {
    final raw = await IsometrikFlutterCallPlatform.instance.getAudioRoutes();
    return IsometrikAudioRoute.listFrom(raw);
  }

  /// Sends call audio to [route].
  Future<void> setAudioRoute(IsometrikAudioRoute route) {
    return IsometrikFlutterCallPlatform.instance.setAudioRoute(route.id);
  }

  Future<bool> canMakeOutgoingCall() {
    return IsometrikFlutterCallPlatform.instance.canMakeOutgoingCall();
  }

  Future<void> reportOutgoingCallConnected() {
    return IsometrikFlutterCallPlatform.instance.reportOutgoingCallConnected();
  }

  Future<void> scheduleHangup({required double seconds}) {
    return IsometrikFlutterCallPlatform.instance.scheduleHangup(
      seconds: seconds,
    );
  }

  Future<void> cancelScheduledHangup() {
    return IsometrikFlutterCallPlatform.instance.cancelScheduledHangup();
  }

  /// Android: `mediaProjection` foreground service for screen share (API 34+).
  Future<void> startScreenCaptureService() {
    return IsometrikFlutterCallPlatform.instance.startScreenCaptureService();
  }

  Future<void> stopScreenCaptureService() {
    return IsometrikFlutterCallPlatform.instance.stopScreenCaptureService();
  }

  /// iOS without CallKit: ringtone + vibration for the in-app incoming screen.
  /// Never throws — a missing ringer must not block the incoming call.
  Future<void> startIncomingRinger({bool inCall = false}) async {
    try {
      await IsometrikFlutterCallPlatform.instance.startIncomingRinger(
        inCall: inCall,
      );
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  Future<void> stopIncomingRinger() async {
    try {
      await IsometrikFlutterCallPlatform.instance.stopIncomingRinger();
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  /// Android: answer the ringing call from the app's incoming screen. `false`
  /// when native did not take it (unsupported); never throws.
  Future<bool> answerIncomingCall({required String callId}) async {
    try {
      return await IsometrikFlutterCallPlatform.instance.answerIncomingCall(
        callId: callId,
      );
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Android: see [IsometrikFlutterCallPlatform.setInAppIncomingUi].
  Future<void> setInAppIncomingUi({required bool enabled}) async {
    try {
      await IsometrikFlutterCallPlatform.instance.setInAppIncomingUi(
        enabled: enabled,
      );
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  /// iOS: native VoIP audio coordinator — stable session + main-runloop watchdog.
  /// **Reuse:** Prefer these over Dart `Future.delayed` when backgrounded / locked.
  Future<void> beginIosVoipCallAudio({
    bool hasVideo = false,
    bool preferSpeaker = false,
  }) async {
    try {
      await IsometrikFlutterCallPlatform.instance.beginIosVoipCallAudio(
        hasVideo: hasVideo,
        preferSpeaker: preferSpeaker,
      );
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  Future<void> refreshIosVoipCallAudio({
    bool hasVideo = false,
    bool preferSpeaker = false,
    bool hardReset = false,
  }) async {
    try {
      await IsometrikFlutterCallPlatform.instance.refreshIosVoipCallAudio(
        hasVideo: hasVideo,
        preferSpeaker: preferSpeaker,
        hardReset: hardReset,
      );
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  Future<void> endIosVoipCallAudio() async {
    try {
      await IsometrikFlutterCallPlatform.instance.endIosVoipCallAudio();
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  /// iOS: stop native session churn after LiveKit `Room.connect` (prevents audio glitch loops).
  Future<void> handoffIosVoipCallAudioToLiveKit() async {
    try {
      await IsometrikFlutterCallPlatform.instance
          .handoffIosVoipCallAudioToLiveKit();
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  /// Legacy alias — prefer [refreshIosVoipCallAudio].
  Future<void> reactivateIosCallAudioSession({
    bool hasVideo = false,
    bool preferSpeaker = false,
    bool hardReset = false,
  }) async {
    try {
      await IsometrikFlutterCallPlatform.instance.reactivateIosCallAudioSession(
        hasVideo: hasVideo,
        preferSpeaker: preferSpeaker,
        hardReset: hardReset,
      );
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  /// iOS PushKit path may already show CallKit; returns whether to skip Dart-initiated
  /// [reportIncomingCall]. Safe on all platforms (false when unsupported).
  Future<bool> wasCallKitReportedNatively() async {
    try {
      return await IsometrikFlutterCallPlatform.instance
          .wasCallKitReportedNatively();
    } on MissingPluginException {
      return false;
    } on PlatformException catch (e) {
      if (e.code == 'channel-error' || e.code == 'not-implemented') {
        return false;
      }
      return false;
    }
  }

  Future<Map<String, dynamic>> requestRuntimePermissions({
    required bool requestMicrophone,
    required bool requestCamera,
  }) {
    return IsometrikFlutterCallPlatform.instance.requestRuntimePermissions(
      requestMicrophone: requestMicrophone,
      requestCamera: requestCamera,
    );
  }

  Stream<IsometrikNativeCallEvent> get events {
    return _sharedEvents ??= IsometrikFlutterCallPlatform.instance
        .events()
        .map(IsometrikNativeCallEvent.fromMap)
        .asBroadcastStream();
  }

  /// iOS: reads a **ring buffer** in `UserDefaults` written on each VoIP push (keys only, outcomes).
  ///
  /// **`pushkit_delegate_invoked`** rows prove the OS called the PushKit delegate (before main/async);
  /// **`pushkit`** rows follow after CallKit handling. Inspect after a suspected missed push (`usedFallbackCallId`,
  /// `callKitError`, `payloadTopLevelKeys`). Cleared via [clearIosPushKitDiagnostics]. Non‑iOS: empty list.
  Future<List<Map<String, dynamic>>> getIosPushKitDiagnostics() async {
    try {
      return await IsometrikFlutterCallPlatform.instance
          .getIosPushKitDiagnostics();
    } on MissingPluginException {
      return <Map<String, dynamic>>[];
    } on PlatformException {
      return <Map<String, dynamic>>[];
    }
  }

  /// Clears persisted VoIP diagnostics (iOS); no‑op elsewhere.
  Future<void> clearIosPushKitDiagnostics() async {
    try {
      await IsometrikFlutterCallPlatform.instance.clearIosPushKitDiagnostics();
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }
}
