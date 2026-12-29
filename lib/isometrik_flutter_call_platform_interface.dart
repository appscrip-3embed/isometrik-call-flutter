import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'isometrik_flutter_call_method_channel.dart';
import 'src/models/incoming_call.dart';

abstract class IsometrikFlutterCallPlatform extends PlatformInterface {
  /// Constructs a IsometrikFlutterCallPlatform.
  IsometrikFlutterCallPlatform() : super(token: _token);

  static final Object _token = Object();

  static IsometrikFlutterCallPlatform _instance =
      MethodChannelIsometrikFlutterCall();

  /// The default instance of [IsometrikFlutterCallPlatform] to use.
  ///
  /// Defaults to [MethodChannelIsometrikFlutterCall].
  static IsometrikFlutterCallPlatform get instance => _instance;

  /// Platform-specific implementations should set this with their own
  /// platform-specific class that extends [IsometrikFlutterCallPlatform] when
  /// they register themselves.
  static set instance(IsometrikFlutterCallPlatform instance) {
    PlatformInterface.verifyToken(instance, _token);
    _instance = instance;
  }

  Future<void> initialize(Map<String, dynamic> configuration) {
    throw UnimplementedError('initialize() has not been implemented.');
  }

  Future<void> updateUserSession({
    required String userId,
    required String userToken,
  }) {
    throw UnimplementedError('updateUserSession() has not been implemented.');
  }

  Future<void> registerForVoipPushes() {
    throw UnimplementedError(
      'registerForVoipPushes() has not been implemented.',
    );
  }

  Future<void> unregisterVoipToken() {
    throw UnimplementedError('unregisterVoipToken() has not been implemented.');
  }

  Future<IsometrikReportIncomingCallResult> reportIncomingCall({
    required String callerName,
    required String callId,
    bool hasVideo = false,
    Map<String, dynamic>? metadata,
  }) {
    throw UnimplementedError('reportIncomingCall() has not been implemented.');
  }

  Future<void> startOutgoingCall({
    required String calleeName,
    required String callId,
    bool hasVideo = false,
    Map<String, dynamic>? metadata,
  }) {
    throw UnimplementedError('startOutgoingCall() has not been implemented.');
  }

  /// Ends the native call. [reason] is one of `local`, `remoteEnded`,
  /// `unanswered`, `answeredElsewhere`, `declinedElsewhere`, `failed`; iOS
  /// passes it to CallKit so Recents shows missed / answered-elsewhere calls
  /// correctly.
  Future<void> endCurrentCall({String? callId, String reason = 'local'}) {
    throw UnimplementedError('endCurrentCall() has not been implemented.');
  }

  /// Plays a call progress tone: `ringback` (loops until [stopCallTone]),
  /// `busy` or `ended` (one-shot). [speaker] routes it to the loudspeaker.
  Future<void> startCallTone({required String tone, bool speaker = false}) {
    throw UnimplementedError('startCallTone() has not been implemented.');
  }

  /// Stops [startCallTone]. iOS: [restoreAudioMode] puts back the audio
  /// session category the tone player replaced when no CallKit call owned
  /// the session (pass `true` only when the call never connected — LiveKit
  /// owns the session once it does). Android tones never change the audio
  /// mode, so it is ignored there.
  Future<void> stopCallTone({bool restoreAudioMode = false}) {
    throw UnimplementedError('stopCallTone() has not been implemented.');
  }

  /// Android: "Ongoing call" foreground service so the microphone keeps
  /// working in the background (the camera pauses there). Its notification
  /// has a "Hang up" action, delivered as an `ongoingCallHangUp` event with
  /// [callId]. Calling it again updates the notification. No-op on iOS, where
  /// CallKit and the `voip` + `audio` background modes cover this.
  Future<void> startOngoingCallService({
    required String title,
    required bool hasVideo,
    int? connectedAtMillis,
    String? callId,
  }) {
    throw UnimplementedError(
      'startOngoingCallService() has not been implemented.',
    );
  }

  /// Stops [startOngoingCallService]. Safe to call when idle.
  Future<void> stopOngoingCallService() {
    throw UnimplementedError(
      'stopOngoingCallService() has not been implemented.',
    );
  }

  Future<void> setMute(bool isMuted) {
    throw UnimplementedError('setMute() has not been implemented.');
  }

  Future<void> setSpeaker(bool isSpeakerOn) {
    throw UnimplementedError('setSpeaker() has not been implemented.');
  }

  /// Android: enter communication audio mode after an incoming call is
  /// answered. No-op on other platforms and in tests that do not override it.
  Future<void> enterCallAudioMode({required bool speaker}) async {}

  /// Audio outputs available right now (earpiece, speaker, AirPods, …).
  ///
  /// Each map has `id`, `name`, `type`
  /// (`receiver|speaker|bluetooth|wired|car|airplay`) and `selected`.
  Future<List<Map<Object?, Object?>>> getAudioRoutes() {
    throw UnimplementedError('getAudioRoutes() has not been implemented.');
  }

  /// Sends call audio to the route with [routeId] (from [getAudioRoutes]).
  Future<void> setAudioRoute(String routeId) {
    throw UnimplementedError('setAudioRoute() has not been implemented.');
  }

  /// Mirrors `ISMCallManager.canMakeAOutgoingCall()` (CXCallObserver).
  Future<bool> canMakeOutgoingCall() {
    throw UnimplementedError('canMakeOutgoingCall() has not been implemented.');
  }

  /// Android: `Settings.Secure.ANDROID_ID`, or null when the platform has none.
  /// Other platforms return null.
  Future<String?> getAndroidId() {
    throw UnimplementedError('getAndroidId() has not been implemented.');
  }

  /// Mirrors `startTheCall()` — report outgoing connected (`reportOutgoingCall connectedAt`).
  Future<void> reportOutgoingCallConnected() {
    throw UnimplementedError(
      'reportOutgoingCallConnected() has not been implemented.',
    );
  }

  /// Mirrors `scheduleCallHangup` — auto end if not answered (seconds).
  Future<void> scheduleHangup({required double seconds}) {
    throw UnimplementedError('scheduleHangup() has not been implemented.');
  }

  /// Android: start the `mediaProjection` foreground service required by
  /// Android 14+ before screen capture begins. Call after the user grants the
  /// capture consent dialog. Not used on iOS (ReplayKit broadcast extension).
  Future<void> startScreenCaptureService() {
    throw UnimplementedError(
      'startScreenCaptureService() has not been implemented.',
    );
  }

  /// Android: stop the screen-capture foreground service. Safe to call when idle.
  Future<void> stopScreenCaptureService() {
    throw UnimplementedError(
      'stopScreenCaptureService() has not been implemented.',
    );
  }

  /// iOS without CallKit: looping ringtone + repeating vibration for the
  /// in-app incoming screen. [inCall] = vibrate only (call waiting).
  Future<void> startIncomingRinger({bool inCall = false}) {
    throw UnimplementedError('startIncomingRinger() has not been implemented.');
  }

  /// Stops [startIncomingRinger]. Safe to call when idle.
  Future<void> stopIncomingRinger() {
    throw UnimplementedError('stopIncomingRinger() has not been implemented.');
  }

  /// Android: answers the ringing call [callId] from the app's own incoming
  /// screen. Native silences it and sends `callAnswered`, as the
  /// notification's Answer does. `false` when not supported (the default),
  /// so the caller handles the answer itself.
  Future<bool> answerIncomingCall({required String callId}) async => false;

  /// Android: the app shows its own incoming screen while it is in front, so
  /// the incoming notification is posted without sound or heads-up then.
  /// No-op by default.
  Future<void> setInAppIncomingUi({required bool enabled}) async {}

  /// Cancel scheduled hangup timer.
  Future<void> cancelScheduledHangup() {
    throw UnimplementedError(
      'cancelScheduledHangup() has not been implemented.',
    );
  }

  /// iOS: start native VoIP audio coordinator + 1s watchdog (CallKit `didActivate` also calls this).
  /// No-op on other platforms.
  Future<void> beginIosVoipCallAudio({
    bool hasVideo = false,
    bool preferSpeaker = false,
  }) {
    throw UnimplementedError(
      'beginIosVoipCallAudio() has not been implemented.',
    );
  }

  /// iOS: idempotent `RTCAudioSession` tune-up. Use [hardReset] once after LiveKit local tracks exist.
  Future<void> refreshIosVoipCallAudio({
    bool hasVideo = false,
    bool preferSpeaker = false,
    bool hardReset = false,
  }) {
    throw UnimplementedError(
      'refreshIosVoipCallAudio() has not been implemented.',
    );
  }

  /// iOS: stop native audio watchdog when the call ends.
  Future<void> endIosVoipCallAudio() {
    throw UnimplementedError('endIosVoipCallAudio() has not been implemented.');
  }

  /// iOS: LiveKit owns `RTCAudioSession` after connect — stops category/mode overrides.
  Future<void> handoffIosVoipCallAudioToLiveKit() {
    throw UnimplementedError(
      'handoffIosVoipCallAudioToLiveKit() has not been implemented.',
    );
  }

  /// iOS only: legacy alias for [refreshIosVoipCallAudio]. No-op on other platforms.
  Future<void> reactivateIosCallAudioSession({
    bool hasVideo = false,
    bool preferSpeaker = false,
    bool hardReset = false,
  }) {
    throw UnimplementedError(
      'reactivateIosCallAudioSession() has not been implemented.',
    );
  }

  /// iOS: whether PushKit already reported the incoming call to CallKit for the
  /// current VoIP push. Reading clears the latch on native. Other platforms: false.
  Future<bool> wasCallKitReportedNatively() {
    throw UnimplementedError(
      'wasCallKitReportedNatively() has not been implemented.',
    );
  }

  /// Android runtime permissions request (camera / microphone).
  Future<Map<String, dynamic>> requestRuntimePermissions({
    required bool requestMicrophone,
    required bool requestCamera,
  }) {
    throw UnimplementedError(
      'requestRuntimePermissions() has not been implemented.',
    );
  }

  Stream<Map<String, dynamic>> events() {
    throw UnimplementedError('events() has not been implemented.');
  }

  /// iOS: persisted ring buffer for last VoIP / CallKit outcomes (survives app restart).
  /// Other platforms return an empty list.
  Future<List<Map<String, dynamic>>> getIosPushKitDiagnostics() {
    throw UnimplementedError(
      'getIosPushKitDiagnostics() has not been implemented.',
    );
  }

  /// iOS only: clears [getIosPushKitDiagnostics] storage. No-op elsewhere.
  Future<void> clearIosPushKitDiagnostics() {
    throw UnimplementedError(
      'clearIosPushKitDiagnostics() has not been implemented.',
    );
  }
}
