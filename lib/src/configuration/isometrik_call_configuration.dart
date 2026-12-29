/// How an audio call becomes a video call when someone turns their camera on.
enum IsometrikVideoUpgradeMode {
  /// WhatsApp style. On a 1:1 audio call, tapping the camera sends a request;
  /// the other person sees "… wants to switch to video" and must accept.
  /// Group calls always behave like [direct].
  requestApproval,

  /// Teams / Meet style. Tapping the camera publishes it straight away; the
  /// other side sees the video without being asked.
  direct,

  /// Audio calls stay audio only: no camera button on audio calls.
  disabled,
}

/// Call progress sounds played by the SDK.
class IsometrikCallSounds {
  const IsometrikCallSounds({
    this.ringback = true,
    this.busy = true,
    this.callEnded = true,
  });

  /// Everything off — the host app plays its own sounds.
  const IsometrikCallSounds.none()
    : ringback = false,
      busy = false,
      callEnded = false;

  /// Caller hears a ringing tone until someone answers.
  final bool ringback;

  /// Caller hears a busy tone when the callee declines.
  final bool busy;

  /// Short tone when the other side hangs up a connected call.
  final bool callEnded;

  Map<String, dynamic> toMap() => <String, dynamic>{
    'ringback': ringback,
    'busy': busy,
    'callEnded': callEnded,
  };
}

/// Text the native layer shows outside Flutter (Android notifications).
/// Override to localize.
class IsometrikNativeCallStrings {
  const IsometrikNativeCallStrings({
    this.incomingAudioCall = 'Incoming voice call',
    this.incomingVideoCall = 'Incoming video call',
    this.ongoingAudioCall = 'Ongoing voice call',
    this.ongoingVideoCall = 'Ongoing video call',
    this.accept = 'Answer',
    this.decline = 'Decline',
    this.hangUp = 'Hang up',
    this.incomingCallsChannelName = 'Incoming calls',
    this.ongoingCallsChannelName = 'Ongoing calls',
    this.screenSharingTitle = 'Sharing your screen',
    this.screenSharingText = 'Your screen is visible to others in the call',
  });

  final String incomingAudioCall;
  final String incomingVideoCall;
  final String ongoingAudioCall;
  final String ongoingVideoCall;
  final String accept;
  final String decline;
  final String hangUp;
  final String incomingCallsChannelName;
  final String ongoingCallsChannelName;
  final String screenSharingTitle;
  final String screenSharingText;

  Map<String, String> toMap() => <String, String>{
    'incomingAudioCall': incomingAudioCall,
    'incomingVideoCall': incomingVideoCall,
    'ongoingAudioCall': ongoingAudioCall,
    'ongoingVideoCall': ongoingVideoCall,
    'accept': accept,
    'decline': decline,
    'hangUp': hangUp,
    'incomingCallsChannelName': incomingCallsChannelName,
    'ongoingCallsChannelName': ongoingCallsChannelName,
    'screenSharingTitle': screenSharingTitle,
    'screenSharingText': screenSharingText,
  };
}

/// Configuration used to bootstrap the calling SDK (mirrors Swift `ISMCallConfiguration` fields).
class IsometrikCallConfiguration {
  const IsometrikCallConfiguration({
    required this.accountId,
    required this.projectId,
    required this.keysetId,
    required this.licenseKey,
    required this.appSecret,
    required this.userSecret,
    this.usePushKit = true,
    this.preferFcmForIncomingCalls = true,
    this.apiBaseUrl = 'https://apis.isometrik.io',
    this.mqttHost = 'connections.isometrik.io',
    this.mqttPort = 2052,
    this.mqttUseTls = false,
    this.httpTimeout = const Duration(seconds: 20),
    this.callHangupTimeOnNoAnswerSeconds = 60,
    this.streamingUrl = 'wss://streaming.isometrik.io',
    @Deprecated(
      'Use videoUpgradeMode. false maps to IsometrikVideoUpgradeMode.disabled.',
    )
    this.videoCallOption = true,
    this.videoUpgradeMode = IsometrikVideoUpgradeMode.requestApproval,
    this.callSounds = const IsometrikCallSounds(),
    this.includeCallsInRecents = true,
    this.callKitIconTemplateImageName,
    this.androidIncomingRingtoneUri,
    this.androidOngoingCallNotification = true,
    this.androidShowCallOverLockScreen = false,
    this.nativeStrings = const IsometrikNativeCallStrings(),
    this.blurIncomingUi = false,
  });

  final String accountId;
  final String projectId;
  final String keysetId;
  final String licenseKey;
  final String appSecret;
  final String userSecret;

  /// When `true` (default on iOS), incoming VoIP uses PushKit and system CallKit UI.
  /// When `false`, the SDK skips all CallKit/PushKit native calls (including MQTT-triggered
  /// incoming); use [IsometrikCallPage] from the host app for in-app call UI.
  final bool usePushKit;

  /// Android: when `true` (default), MQTT `meetingCreated` does not start a
  /// second incoming ring — FCM ([handleIncomingCallPush]) or foreground FCM
  /// owns incoming UI, like PushKit on iOS. Chat/group policy is unchanged.
  final bool preferFcmForIncomingCalls;

  /// REST base (Swift hard-coded `https://apis.isometrik.io`).
  final String apiBaseUrl;

  /// MQTT broker host (Swift `ISMCallConfiguration.MQTTHost`).
  final String mqttHost;

  /// MQTT port (Swift `ISMCallConfiguration.MQTTPort`).
  final int mqttPort;

  /// Connect to MQTT over TLS. The broker credentials (license key + keyset)
  /// are sent in the CONNECT packet, so turn this on — with the broker's TLS
  /// [mqttPort] — whenever your Isometrik cluster offers it.
  final bool mqttUseTls;

  /// Per-request timeout for REST calls. A hung request otherwise leaves the
  /// call screen stuck on "Calling…".
  final Duration httpTimeout;

  /// No-answer timeout (Swift `callHangupTimeOnNoAnswer`).
  final double callHangupTimeOnNoAnswerSeconds;

  /// LiveKit / streaming URL for documentation and host apps.
  final String streamingUrl;

  /// Legacy switch for video upgrades — see [videoUpgradeMode].
  final bool videoCallOption;

  /// What the camera button does on an audio call. See [IsometrikVideoUpgradeMode].
  final IsometrikVideoUpgradeMode videoUpgradeMode;

  /// Ringback / busy / call-ended tones.
  final IsometrikCallSounds callSounds;

  /// iOS: log CallKit calls (incoming, outgoing, missed) in the Phone app's
  /// Recents. Requires `usePushKit: true`.
  final bool includeCallsInRecents;

  /// iOS: name of a template image in the host app's asset catalog shown on
  /// the CallKit screen (40×40 pt, single colour + alpha).
  final String? callKitIconTemplateImageName;

  final bool blurIncomingUi;

  /// Optional custom ringtone URI for Android incoming calls.
  ///
  /// Example values:
  /// - `content://media/internal/audio/media/105`
  /// - `android.resource://com.example.app/raw/incoming_call`
  ///
  /// If null/empty/invalid, SDK falls back to device default ringtone.
  final String? androidIncomingRingtoneUri;

  /// Android: keep an "Ongoing call" foreground service + notification while
  /// a call is connected. Without it, Android 9+ silences the microphone as
  /// soon as the app goes to the background.
  final bool androidOngoingCallNotification;

  /// Android: while a call rings or is live, show the app's Activity over the
  /// lock screen and turn the screen on (`setShowWhenLocked` /
  /// `setTurnScreenOn`), so the incoming and call screens work without
  /// unlocking, as in WhatsApp. Both are cleared when the call ends.
  ///
  /// Off by default: a Flutter app is usually one Activity, so while a call
  /// is live **every screen of the app** is reachable over the lock screen
  /// (leave or minimize the call page). Turn it on only if your app keeps the
  /// call page on top while the phone is locked. Off, the call rings on the
  /// lock screen as a notification and Answer asks to unlock.
  final bool androidShowCallOverLockScreen;

  /// Localized text for native notifications.
  final IsometrikNativeCallStrings nativeStrings;

  /// [videoUpgradeMode], with the legacy [videoCallOption] applied.
  IsometrikVideoUpgradeMode get effectiveVideoUpgradeMode =>
      // ignore: deprecated_member_use_from_same_package
      videoCallOption ? videoUpgradeMode : IsometrikVideoUpgradeMode.disabled;

  /// Values the native layer needs. Secrets stay in Dart: REST and MQTT run
  /// there, so they are never handed to native code.
  Map<String, dynamic> toNativeMap() {
    return <String, dynamic>{
      'usePushKit': usePushKit,
      'callHangupTimeOnNoAnswerSeconds': callHangupTimeOnNoAnswerSeconds,
      'videoUpgradeMode': effectiveVideoUpgradeMode.name,
      'androidIncomingRingtoneUri': androidIncomingRingtoneUri,
      'androidOngoingCallNotification': androidOngoingCallNotification,
      'androidShowCallOverLockScreen': androidShowCallOverLockScreen,
      'includeCallsInRecents': includeCallsInRecents,
      'callKitIconTemplateImageName': callKitIconTemplateImageName,
      'callSounds': callSounds.toMap(),
      'strings': nativeStrings.toMap(),
      'blurIncomingUi': blurIncomingUi,
    };
  }
}
