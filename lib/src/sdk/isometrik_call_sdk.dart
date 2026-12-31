import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:permission_handler/permission_handler.dart';

import '../api/isometrik_api_error.dart';
import '../api/isometrik_http_client.dart';
import '../configuration/isometrik_call_configuration.dart';
import '../models/json_parsing.dart';
import '../models/models.dart';
import '../platform/isometrik_flutter_call_facade.dart';
import '../repositories/auth_repository.dart';
import '../repositories/meeting_repository.dart';
import '../router/isometrik_meeting_router.dart';
import '../services/isometrik_device_id.dart';
import '../services/isometrik_mqtt_service.dart';
import '../services/isometrik_pushkit_token_store.dart';
import '../services/isometrik_session_state.dart';
import '../ui/isometrik_call_controller.dart';
import '../utils/isometrik_log.dart';
import '../utils/member_event.dart';

const String _tag = 'CallSdk';

class IsometrikCallPermissionsResult {
  const IsometrikCallPermissionsResult({
    required this.microphoneGranted,
    required this.cameraGranted,
    required this.requiresSettingsAction,
    this.message,
  });

  final bool microphoneGranted;
  final bool cameraGranted;
  final bool requiresSettingsAction;
  final String? message;

  bool get isGranted => microphoneGranted && cameraGranted;
}

/// True when the Flutter method channel has no native implementation (web, tests, or
/// plugin not registered). In that case REST/MQTT can still work; only CallKit/PushKit
/// bridge calls should be skipped — see [IsometrikCallSdk.updateUserSession].
bool _isNativeBridgeUnavailable(Object error) {
  if (error is MissingPluginException) {
    return true;
  }
  if (error is PlatformException) {
    if (error.code == 'channel-error' || error.code == 'not-implemented') {
      return true;
    }
    final String? m = error.message;
    if (m != null && m.contains('Unable to establish connection')) {
      return true;
    }
  }
  return false;
}

/// True when iOS CallKit cannot place an outgoing call (Simulator / unsupported).
/// Native code normally skips CallKit on the Simulator; this catches older plugins or
/// edge cases so REST + [meetingRouterContext] + in-app call UI still succeed.
bool _isCallKitOutgoingUnsupported(Object error) {
  if (error is PlatformException) {
    if (error.code == 'callkit_unsupported_simulator') {
      return true;
    }
    final String m = (error.message ?? '').toLowerCase();
    if (m.contains('simulator') &&
        (m.contains('callkit') || m.contains('outgoing'))) {
      return true;
    }
  }
  return false;
}

Future<void> _startOutgoingCallSkippingSimulatorFailures(
  IsometrikFlutterCall native, {
  required IsometrikCallDisplayUser callee,
  required String callId,
  required bool hasVideo,
  required Map<String, dynamic> metadata,
}) async {
  try {
    await native.startOutgoingCall(
      callee: callee,
      callId: callId,
      hasVideo: hasVideo,
      metadata: metadata,
    );
  } catch (e, st) {
    if (_isCallKitOutgoingUnsupported(e)) {
      IsometrikLog.i(
        _tag,
        'outgoing CallKit skipped (simulator / unsupported): $e',
      );
      return;
    }
    Error.throwWithStackTrace(e, st);
  }
}

Future<void> _invokeNativeBridgeIgnoringMissingPlugin(
  Future<void> Function() call, {
  String? debugLabel,
}) async {
  try {
    await call();
  } catch (e, st) {
    if (_isNativeBridgeUnavailable(e)) {
      IsometrikLog.d(
        _tag,
        'native bridge skipped'
        '${debugLabel != null ? ' ($debugLabel)' : ''}: $e',
      );
      return;
    }
    Error.throwWithStackTrace(e, st);
  }
}

/// High-level SDK matching Swift `IsometrikCall` + `ISMCallManager` + `ISMCallMeetingViewModel` + `ISMMQTTManager`.
///
/// Use one instance per app (or inject for tests).
class IsometrikCallSdk {
  IsometrikCallSdk._();
  static final IsometrikCallSdk _instance = IsometrikCallSdk._();
  factory IsometrikCallSdk() => _instance;
  static IsometrikCallSdk get instance => _instance;

  final IsometrikSessionState session = IsometrikSessionState();
  final IsometrikPushKitTokenStore pushKitTokenStore =
      IsometrikPushKitTokenStore();
  final IsometrikFlutterCall native = IsometrikFlutterCall();
  final IsometrikMqttService mqtt = IsometrikMqttService();

  /// Shared with [meetingRouter] — keep in sync with call UI / CallKit (see INTEGRATION.md).
  final IsometrikMeetingRouterContext meetingRouterContext =
      IsometrikMeetingRouterContext();

  IsometrikMeetingRouter? _meetingRouter;

  /// Lazily built router over [meetingRouterContext]; use [attachMeetingRouterToMqtt] after MQTT connects.
  IsometrikMeetingRouter get meetingRouter =>
      _meetingRouter ??= IsometrikMeetingRouter(context: meetingRouterContext);

  IsometrikHttpClient? _http;
  IsometrikMeetingRepository? _meetings;
  IsometrikAuthRepository? _auth;

  StreamSubscription<IsometrikNativeCallEvent>? _nativeSub;

  /// Call events that reached Dart before [enableAutoCallHandling] subscribed.
  ///
  /// `native.events` is a broadcast stream: the first listener (attached in
  /// [initialize]) makes iOS replay events buffered while the app was
  /// launching (killed-state PushKit / CallKit Accept). The auto handler
  /// subscribes later, so without this list it would miss them.
  final List<_EarlyCallEvent> _earlyCallEvents = <_EarlyCallEvent>[];

  static const Set<String> _earlyCallEventTypes = <String>{
    'incomingVoipPush',
    'callAnswered',
    'callEnded',
    'incomingCallClosed',
    'providerReset',
  };

  /// Older early events are dropped (the call has rung out by then).
  static const Duration _earlyCallEventMaxAge = Duration(seconds: 60);
  static const int _earlyCallEventMaxCount = 32;

  // ---------------------------------------------------------------------------
  // Auto call handling (mirrors Swift ISMCallManager global MQTT + CallKit)
  // ---------------------------------------------------------------------------

  StreamSubscription<IsometrikRoutedMeetingEvent>? _autoMqttSub;
  StreamSubscription<IsometrikNativeCallEvent>? _autoNativeSub;
  void Function(IsometrikCallController controller)? _onShowCallPage;
  void Function(IsometrikIncomingCall call)? _onShowIncomingCall;
  bool _triggerPermissionsOnIncomingAccept = true;

  /// Ringing call for the in-app incoming UI, or `null` when nothing rings.
  ///
  /// Only set when [usesInAppIncomingUi] is true. [IsometrikIncomingCallPage]
  /// listens to this and closes itself when the caller cancels, the call is
  /// answered elsewhere, or it times out.
  final ValueNotifier<IsometrikIncomingCall?> inAppIncomingCall =
      ValueNotifier<IsometrikIncomingCall?>(null);
  Timer? _inAppIncomingTimeout;
  bool _inAppRinging = false;

  /// Stored incoming meeting for use when native `callAnswered` fires.
  /// Set by [reportIncomingCallFromMeeting], consumed by auto native handler.
  IsometrikMeeting? _pendingIncomingMeeting;

  /// Prevent duplicate incoming UI when multiple triggers arrive (push + MQTT
  /// meetingCreated). Only one incoming UI should be shown at a time.
  bool _isIncomingCallShown = false;

  /// Stable meeting/call id for the currently shown incoming UI.
  String? _incomingCallId;

  /// Prevent duplicate incoming call UI when both PushKit and MQTT arrive.
  final Set<String> _reportedIncomingMeetingIds = <String>{};

  /// Idempotency: if native emits `callAnswered` multiple times for the same
  /// incoming call, ignore subsequent duplicates.
  String? _lastIncomingCallAnsweredMeetingId;

  /// Idempotency: if native emits `callEnded` multiple times for the same
  /// call, ignore subsequent duplicates.
  String? _lastIncomingCallEndedMeetingId;

  /// While user is accepting via CallKit, ignore `callEnded` for this meeting
  /// (duplicate CallKit UI dismisses the extra UUID and must not `leaveMeeting`).
  String? _incomingAcceptInProgressMeetingId;
  DateTime? _incomingAcceptStartedAt;

  /// Meeting ended by server/MQTT; when native `callEnded` follows this
  /// signal we must skip leave/reject API to avoid 400 "already ended".
  String? _lastServerEndedMeetingId;

  /// Snapshot of previous active call when a waiting incoming call is shown.
  bool _hasCallWaitingSnapshot = false;
  String? _callWaitingPreviousMeetingId;
  String? _callWaitingPreviousUiMeetingId;
  String? _callWaitingPreviousAnsweredDeviceId;
  String? _waitingCallAcceptInProgressMeetingId;
  DateTime? _waitingCallAcceptStartedAt;

  /// Best-effort guard for caller-side loopback pushes/MQTT that can arrive
  /// before outgoing state is fully propagated.
  String? _lastLocalOutgoingMeetingId;
  DateTime? _lastLocalOutgoingAt;

  /// Idempotency guards for terminal REST actions so UI end + native end event
  /// cannot issue duplicate leave/reject requests for the same meeting.
  final Set<String> _leaveInFlightMeetingIds = <String>{};
  final Set<String> _rejectInFlightMeetingIds = <String>{};

  /// Meetings this device already left / rejected, or the server ended, with
  /// when. Native `callEnded` echoes (CallKit / Android report the end we just
  /// asked for) must not send a second leave / reject. Not cleared by
  /// [_resetRuntimeCallState]; entries expire after [_terminatedTtl].
  final Map<String, DateTime> _terminatedMeetings = <String, DateTime>{};
  static const Duration _terminatedTtl = Duration(minutes: 2);

  /// Meetings known to be group calls. MQTT end / reject payloads often omit
  /// the member list, so group-ness is remembered from create / ring / accept.
  final Set<String> _groupMeetingIds = <String>{};

  /// v2 ("public") meetings: created or joined through `/meetings/v2/*`.
  /// Stop / leave / signalling go through the v2 routes for these.
  final Set<String> _publicMeetingIds = <String>{};

  /// LiveKit data senders for public meetings, set by the
  /// [IsometrikCallController] whose room is connected.
  final Map<String, Future<void> Function(List<int> payload)>
  _publicSignalChannels = <String, Future<void> Function(List<int>)>{};

  /// When each incoming call started ringing (for [callLog] entries).
  final Map<String, DateTime> _incomingRingStartedAt = <String, DateTime>{};

  /// Meetings already written to [callLog] (one entry per call).
  final Map<String, DateTime> _loggedMeetings = <String, DateTime>{};

  final StreamController<IsometrikCallLogEntry> _callLogController =
      StreamController<IsometrikCallLogEntry>.broadcast();

  final StreamController<IsometrikApiError> _sessionExpiredController =
      StreamController<IsometrikApiError>.broadcast();
  bool _sessionExpiredNotified = false;

  /// Fires once per session when a request made with the user's token
  /// returns 401 (the token expired or was revoked). Log the user in again
  /// and call [updateUserSession]; that re-arms it. Same as the web SDK's
  /// `sessionExpired` event.
  Stream<IsometrikApiError> get sessionExpired =>
      _sessionExpiredController.stream;

  /// Test hook: behave as if a request with the user's token returned 401.
  @visibleForTesting
  void debugReportUnauthorized(IsometrikApiError error) =>
      _onUnauthorized(error);

  void _onUnauthorized(IsometrikApiError error) {
    if (_sessionExpiredNotified || !session.hasSession) return;
    _sessionExpiredNotified = true;
    IsometrikLog.w(_tag, 'session expired (401)', error);
    if (!_sessionExpiredController.isClosed) {
      _sessionExpiredController.add(error);
    }
  }

  /// One entry per finished call — outgoing and incoming, answered or not
  /// (missed, declined, cancelled, no answer, answered elsewhere). Persist
  /// them to show a call history.
  Stream<IsometrikCallLogEntry> get callLog => _callLogController.stream;

  /// Called by [IsometrikCallController] (answered / outgoing calls) and the
  /// SDK itself (incoming calls that were never answered). The first entry
  /// per meeting wins.
  void reportCallLog(IsometrikCallLogEntry entry) {
    final mid = entry.meetingId.trim();
    if (mid.isEmpty) return;
    _pruneExpired(_loggedMeetings);
    if (_loggedMeetings.containsKey(mid)) return;
    _loggedMeetings[mid] = DateTime.now();
    IsometrikLog.i(_tag, 'call log: $entry');
    if (!_callLogController.isClosed) _callLogController.add(entry);
  }

  static void _pruneExpired(Map<String, DateTime> map) {
    final now = DateTime.now();
    map.removeWhere((_, at) => now.difference(at) > _terminatedTtl);
  }

  void _markTerminated(String? meetingId) {
    final mid = meetingId?.trim() ?? '';
    if (mid.isEmpty) return;
    _pruneExpired(_terminatedMeetings);
    _terminatedMeetings[mid] = DateTime.now();
  }

  /// True when this device already left / rejected [meetingId] or the server
  /// ended it (within the last couple of minutes).
  bool isMeetingTerminated(String? meetingId) {
    final mid = meetingId?.trim() ?? '';
    if (mid.isEmpty) return false;
    _pruneExpired(_terminatedMeetings);
    return _terminatedMeetings.containsKey(mid);
  }

  /// Logs an incoming call that ended without being answered on this device.
  void _logUnansweredIncoming(
    String meetingId,
    IsometrikCallEndReason reason, {
    IsometrikMeeting? meeting,
  }) {
    // Only calls that rang here — never an outgoing call's native echo.
    final ringStartedAt = _incomingRingStartedAt.remove(meetingId);
    if (ringStartedAt == null) return;
    final m = meeting ?? _pendingIncomingMeeting;
    final now = DateTime.now();
    final isGroup =
        _groupMeetingIds.contains(meetingId) || _isGroupCall(primary: m);
    reportCallLog(
      IsometrikCallLogEntry(
        meetingId: meetingId,
        direction: IsometrikCallDirection.incoming,
        endReason: reason,
        startedAt: ringStartedAt,
        endedAt: now,
        isVideo: m?.indicatesVideoCall ?? false,
        isGroup: isGroup,
        peerName: m == null ? null : _resolveIncomingCallerName(meeting: m),
        peerImageUrl: _resolveIncomingImageUrl(primary: m),
      ),
    );
  }

  /// Diagnostic: whether an incoming call UI is currently shown.
  bool get isIncomingCallShown => _isIncomingCallShown;

  IsometrikCallConfiguration? get configuration => session.configuration;
  bool get blurIncomingUi => session.configuration?.blurIncomingUi ?? false;

  /// What the camera button does on an audio call (see [IsometrikVideoUpgradeMode]).
  IsometrikVideoUpgradeMode get videoUpgradeMode =>
      session.configuration?.effectiveVideoUpgradeMode ??
      IsometrikVideoUpgradeMode.requestApproval;

  /// Progress tones enabled by the host app.
  IsometrikCallSounds get callSounds =>
      session.configuration?.callSounds ?? const IsometrikCallSounds();

  /// True when iOS should invoke CallKit/PushKit native call UI.
  ///
  /// Always `false` on Android. When [IsometrikCallConfiguration.usePushKit] is
  /// `false` on iOS, REST/MQTT and in-app [IsometrikCallPage] still work; no
  /// CallKit methods are invoked from Dart.
  bool get usesNativeCallKit =>
      defaultTargetPlatform == TargetPlatform.iOS &&
      (session.configuration?.usePushKit ?? false);

  /// iOS PushKit owns incoming; Android MQTT rings in-app (FCM dedupes duplicates).
  bool get _deferIncomingRingToPushTrigger => usesNativeCallKit;

  /// Whether Dart should invoke native call-session bridge methods.
  ///
  /// `false` only on iOS when [IsometrikCallConfiguration.usePushKit] is
  /// `false`. Android always uses the native notification/ConnectionService bridge.
  bool get invokesNativeCallBridge =>
      defaultTargetPlatform != TargetPlatform.iOS || usesNativeCallKit;

  bool get _skipIosCallKit =>
      defaultTargetPlatform == TargetPlatform.iOS && !usesNativeCallKit;

  /// True when incoming calls need the in-app incoming screen: iOS without
  /// CallKit has no system UI, so Accept / Decline must come from Flutter.
  bool get usesInAppIncomingUi => _skipIosCallKit;

  /// Android with `onShowIncomingCall`: [IsometrikIncomingCallPage] for a
  /// ringing call (WhatsApp style), next to the notification. Native still
  /// rings and times the call out; Answer / Decline go through it.
  bool get _androidInAppIncoming =>
      defaultTargetPlatform == TargetPlatform.android &&
      _onShowIncomingCall != null;

  bool get _showsInAppIncoming => usesInAppIncomingUi || _androidInAppIncoming;

  /// App visible enough to show [IsometrikIncomingCallPage] without a heads-up.
  ///
  /// `inactive` can still mean the activity has no window focus (home screen,
  /// another app on top). Matching Android [useInAppIncomingNotification]: only
  /// [AppLifecycleState.resumed] suppresses the heads-up / full-screen intent.
  bool get _hostForegroundForInAppIncoming {
    try {
      return WidgetsBinding.instance.lifecycleState ==
          AppLifecycleState.resumed;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _canMakeOutgoingNativeCall() async {
    if (_skipIosCallKit) return true;
    return native.canMakeOutgoingCall();
  }

  Future<void> _startOutgoingNativeCallIfEnabled({
    required IsometrikCallDisplayUser callee,
    required String callId,
    required bool hasVideo,
    required Map<String, dynamic> metadata,
  }) async {
    if (_skipIosCallKit) return;
    await _startOutgoingCallSkippingSimulatorFailures(
      native,
      callee: callee,
      callId: callId,
      hasVideo: hasVideo,
      metadata: metadata,
    );
  }

  Future<void> _scheduleNativeHangupIfEnabled(double seconds) async {
    if (_skipIosCallKit) return;
    await native.scheduleHangup(seconds: seconds);
  }

  Future<void> _cancelNativeHangupIfEnabled() async {
    if (_skipIosCallKit) return;
    await native.cancelScheduledHangup();
  }

  Future<void> _reportOutgoingConnectedNativeIfEnabled() async {
    if (_skipIosCallKit) return;
    await native.reportOutgoingCallConnected();
  }

  Future<void> _endNativeCallKitSessionIfEnabled(
    IsometrikNativeEndReason reason,
  ) async {
    if (_skipIosCallKit) return;
    await native.cancelScheduledHangup();
    await native.endCurrentCall(reason: reason);
  }

  bool _isIosCallKitLifecycleEvent(String type) {
    return type == 'incomingVoipPush' ||
        type == 'providerReset' ||
        type == 'callAnswered' ||
        type == 'callEnded';
  }

  void _markLocalOutgoingMeeting(String meetingId) {
    _lastLocalOutgoingMeetingId = meetingId;
    _lastLocalOutgoingAt = DateTime.now();
  }

  bool _isLikelyLocalOutgoingLoopback(String meetingId) {
    final lastMid = _lastLocalOutgoingMeetingId;
    final at = _lastLocalOutgoingAt;
    if (lastMid == null || at == null) return false;
    if (lastMid != meetingId) return false;
    // Outgoing loopback events typically arrive right after call creation.
    return DateTime.now().difference(at) <= const Duration(seconds: 25);
  }

  String _firstNonEmpty(List<String?> values, {String fallback = ''}) {
    for (final value in values) {
      final trimmed = value?.trim();
      if (trimmed != null && trimmed.isNotEmpty) {
        return trimmed;
      }
    }
    return fallback;
  }

  /// Prefer initiator/sender fields, then the [members] entry matching initiator/sender ids
  /// (first member is often not the caller in multi-party payloads).
  String? _peerNameFromMatchingMember(IsometrikMeeting? meeting) {
    if (meeting?.members == null || meeting!.members!.isEmpty) return null;
    final candidates = <String>{
      for (final s in <String?>[
        meeting.initiatorIdentifier,
        meeting.senderId,
        meeting.userId,
        meeting.createdBy,
      ])
        if (s != null && s.trim().isNotEmpty) s.trim(),
    };
    if (candidates.isEmpty) return null;
    for (final m in meeting.members!) {
      final mid = m.memberId?.trim();
      final ident = m.memberIdentifier?.trim();
      final name = m.memberName?.trim();
      if (name == null || name.isEmpty) continue;
      if (mid != null && candidates.contains(mid)) return name;
      if (ident != null && candidates.contains(ident)) return name;
    }
    return null;
  }

  String _resolvePeerName({
    IsometrikMeeting? primary,
    IsometrikMeeting? secondary,
    String fallback = 'Unknown',
  }) {
    final fromMembers = <String?>[
      _peerNameFromMatchingMember(primary),
      _peerNameFromMatchingMember(secondary),
      (primary?.members != null && primary!.members!.isNotEmpty)
          ? primary.members!.first.memberName
          : null,
      (secondary?.members != null && secondary!.members!.isNotEmpty)
          ? secondary.members!.first.memberName
          : null,
    ];
    return _firstNonEmpty(<String?>[
      primary?.initiatorName,
      secondary?.initiatorName,
      primary?.senderName,
      secondary?.senderName,
      ...fromMembers,
      primary?.initiatorIdentifier,
      secondary?.initiatorIdentifier,
      primary?.senderId,
      secondary?.senderId,
      primary?.createdBy,
      secondary?.createdBy,
    ], fallback: fallback);
  }

  /// VoIP / accept payloads may only expose `hasVideo` or `audioOnly` without `customType`.
  bool _meetingIndicatesVideo(
    IsometrikMeeting? meeting, {
    bool nativeHasVideo = false,
  }) {
    if (nativeHasVideo) return true;
    if (meeting == null) return false;
    return meeting.indicatesVideoCall;
  }

  IsometrikLiveCallType _resolveCallType({
    IsometrikMeeting? primary,
    IsometrikMeeting? secondary,
    IsometrikLiveCallType fallback = IsometrikLiveCallType.audioCall,
    bool nativeHasVideo = false,
  }) {
    if (_meetingIndicatesVideo(primary, nativeHasVideo: nativeHasVideo) ||
        _meetingIndicatesVideo(secondary)) {
      return IsometrikLiveCallType.videoCall;
    }
    final customType = _firstNonEmpty(<String?>[
      primary?.customType,
      secondary?.customType,
    ]);
    if (customType.isNotEmpty) {
      return IsometrikMeeting(customType: customType).callType;
    }
    final audioOnly = primary?.audioOnly ?? secondary?.audioOnly;
    if (audioOnly != null) {
      return audioOnly
          ? IsometrikLiveCallType.audioCall
          : IsometrikLiveCallType.videoCall;
    }
    return fallback;
  }

  /// Not [_resolveCallType]: that returns `videoCall` for any video meeting
  /// (group ones included) and `audioCall` for audio group calls.
  bool _isGroupCall({IsometrikMeeting? primary, IsometrikMeeting? secondary}) {
    return (primary?.isGroupMeeting ?? false) ||
        (secondary?.isGroupMeeting ?? false);
  }

  /// Incoming title: the person calling for 1:1, the **group name** for a
  /// group call (the caller goes in [IsometrikIncomingCall.initiatorName]).
  String _resolveIncomingCallerName({required IsometrikMeeting meeting}) {
    if (_isGroupCall(primary: meeting)) {
      return meeting.groupTitle ?? 'Group call';
    }
    return _resolvePeerName(primary: meeting, fallback: 'Unknown');
  }

  /// Incoming photo: the caller's for 1:1, the group's for a group call.
  String? _resolveIncomingImageUrl({
    IsometrikMeeting? primary,
    IsometrikMeeting? secondary,
  }) {
    final isGroup = _isGroupCall(primary: primary, secondary: secondary);
    final value = _firstNonEmpty(<String?>[
      if (isGroup) ...<String?>[
        primary?.meetingImageUrl,
        secondary?.meetingImageUrl,
      ] else ...<String?>[
        primary?.initiatorImageUrl,
        secondary?.initiatorImageUrl,
      ],
    ]);
    return value.isEmpty ? null : value;
  }

  /// First non-empty `members` list (accept responses can omit it).
  List<IsometrikCallMember> _resolveMembers({
    IsometrikMeeting? primary,
    IsometrikMeeting? secondary,
  }) {
    for (final m in <IsometrikMeeting?>[primary, secondary]) {
      final list = m?.members;
      if (list != null && list.isNotEmpty) return list;
    }
    return const <IsometrikCallMember>[];
  }

  bool _meetingHasDisplayName(IsometrikMeeting m) {
    if ((m.initiatorName?.trim().isNotEmpty ?? false) ||
        (m.senderName?.trim().isNotEmpty ?? false)) {
      return true;
    }
    return _peerNameFromMatchingMember(m) != null;
  }

  /// MQTT can refresh the pending meeting with sparse payloads — keep VoIP-derived caller/video hints.
  IsometrikMeeting _mergeIncomingPendingDetail(
    IsometrikMeeting incoming,
    IsometrikMeeting? previous,
  ) {
    if (previous == null) return incoming;
    var merged = incoming;
    if (!_meetingHasDisplayName(incoming)) {
      final hint = (previous.initiatorName?.trim().isNotEmpty ?? false)
          ? previous.initiatorName
          : previous.senderName;
      merged = merged.withVoipNativeCallerHint(hint);
    }
    if (!_meetingIndicatesVideo(merged) && _meetingIndicatesVideo(previous)) {
      merged = merged.withVideoCallForced();
    }
    return merged;
  }

  Future<IsometrikCallPermissionsResult> ensureCallPermissions({
    required bool hasVideo,
  }) async {
    // Android: use native plugin permission request for reliable SDK-level control.
    if (defaultTargetPlatform == TargetPlatform.android) {
      try {
        final response = await native.requestRuntimePermissions(
          requestMicrophone: true,
          requestCamera: hasVideo,
        );
        final microphoneGranted = response['microphoneGranted'] == true;
        final cameraGranted = hasVideo
            ? response['cameraGranted'] == true
            : true;
        final requiresSettingsAction =
            response['requiresSettingsAction'] == true;
        if (microphoneGranted && cameraGranted) {
          return const IsometrikCallPermissionsResult(
            microphoneGranted: true,
            cameraGranted: true,
            requiresSettingsAction: false,
          );
        }
        final missing = <String>[
          if (!microphoneGranted) 'Microphone',
          if (!cameraGranted) 'Camera',
        ];
        final missingText = missing.join(' and ');
        return IsometrikCallPermissionsResult(
          microphoneGranted: microphoneGranted,
          cameraGranted: cameraGranted,
          requiresSettingsAction: requiresSettingsAction,
          message: requiresSettingsAction
              ? '$missingText permission is required. Please enable it from Settings.'
              : '$missingText permission is required to continue this call.',
        );
      } catch (e) {
        // Backward compatibility: if native Android side is older and does not
        // expose `requestRuntimePermissions`, fall back to permission_handler.
        if (_isNativeBridgeUnavailable(e)) {
          IsometrikLog.d(
            _tag,
            'native Android permission bridge unavailable, '
            'falling back to permission_handler: $e',
          );
        } else {
          rethrow;
        }
      }
    }

    // iOS (and Android fallback): permission_handler runtime bridge.
    if (defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.android) {
      final required = <Permission>[
        Permission.microphone,
        if (hasVideo) Permission.camera,
      ];
      final statuses = await required.request();
      final mic = statuses[Permission.microphone]?.isGranted ?? false;
      final cam = hasVideo
          ? (statuses[Permission.camera]?.isGranted ?? false)
          : true;
      final needsSettings = statuses.values.any(
        (s) => s.isPermanentlyDenied || s.isRestricted,
      );
      if (mic && cam) {
        return const IsometrikCallPermissionsResult(
          microphoneGranted: true,
          cameraGranted: true,
          requiresSettingsAction: false,
        );
      }
      final missing = <String>[if (!mic) 'Microphone', if (!cam) 'Camera'];
      final missingText = missing.join(' and ');
      return IsometrikCallPermissionsResult(
        microphoneGranted: mic,
        cameraGranted: cam,
        requiresSettingsAction: needsSettings,
        message: needsSettings
            ? '$missingText permission is required. Please enable it from Settings.'
            : '$missingText permission is required to continue this call.',
      );
    }

    return const IsometrikCallPermissionsResult(
      microphoneGranted: true,
      cameraGranted: true,
      requiresSettingsAction: false,
    );
  }

  Future<bool> openPermissionSettings() => openAppSettings();

  /// Direct REST access (same as Swift `ISMCallMeetingViewModel`).
  IsometrikMeetingRepository get meetings {
    final m = _meetings;
    if (m == null) {
      throw StateError('Call IsometrikCallSdk.initialize() first.');
    }
    return m;
  }

  /// Test hook: use [repository] for REST without [initialize].
  @visibleForTesting
  set debugMeetingRepository(IsometrikMeetingRepository? repository) =>
      _meetings = repository;

  /// Test hook: use [client] for all REST (meetings, auth, uploads) without
  /// [initialize].
  @visibleForTesting
  set debugHttpClient(IsometrikHttpClient client) {
    _http = client;
    _meetings = IsometrikMeetingRepository(client);
    _auth = IsometrikAuthRepository(client);
  }

  /// Auth / user search (Swift `fetchUsers` + `authenticate`).
  IsometrikAuthRepository get auth {
    final a = _auth;
    if (a == null) {
      throw StateError('Call IsometrikCallSdk.initialize() first.');
    }
    return a;
  }

  /// Bootstrap configuration, HTTP clients, and native layer.
  ///
  /// [apiDebugLog] — optional sink for each HTTP request/response (truncated); use in examples or diagnostics.
  ///
  /// [apiDebugLogIncludeSecrets] — when true with [apiDebugLog], logs full `appSecret` / `userSecret` /
  /// `licenseKey`, `userToken`, and JSON bodies (passwords). **Never use in production.**
  Future<void> initialize(
    IsometrikCallConfiguration configuration, {
    IsometrikHttpDebugLog? apiDebugLog,
    bool apiDebugLogIncludeSecrets = false,
  }) async {
    session.configuration = configuration;
    session.deviceId ??= await IsometrikDeviceId.instance.resolve();

    _http?.close();
    _http = IsometrikHttpClient(
      baseUrl: configuration.apiBaseUrl,
      meetingHeaders: () => <String, String>{
        'appSecret': configuration.appSecret,
        'userToken': session.userToken ?? '',
        'licenseKey': configuration.licenseKey,
      },
      authHeaders: () => <String, String>{
        'appSecret': configuration.appSecret,
        'userSecret': configuration.userSecret,
        'licenseKey': configuration.licenseKey,
      },
      debugLog: apiDebugLog,
      debugLogFullSecrets: apiDebugLogIncludeSecrets,
      timeout: configuration.httpTimeout,
      onUnauthorized: _onUnauthorized,
    );
    _meetings = IsometrikMeetingRepository(_http!);
    _auth = IsometrikAuthRepository(_http!);

    await _invokeNativeBridgeIgnoringMissingPlugin(
      () => native.initialize(configuration),
      debugLabel: 'initialize',
    );
    _attachNativeListeners();
  }

  void _attachNativeListeners() {
    _nativeSub?.cancel();
    _nativeSub = native.events.listen((IsometrikNativeCallEvent e) async {
      if (_autoNativeSub == null && _earlyCallEventTypes.contains(e.type)) {
        _earlyCallEvents.add(_EarlyCallEvent(e, DateTime.now()));
        // Bounded: a host that never enables auto handling must not leak.
        if (_earlyCallEvents.length > _earlyCallEventMaxCount) {
          _earlyCallEvents.removeAt(0);
        }
        return;
      }
      if (e.type == 'voipTokenUpdated') {
        if (_skipIosCallKit) return;
        final token = e.payload['token'] as String?;
        if (token == null) {
          return;
        }
        pushKitTokenStore.newToken = token;
        if (session.hasSession && pushKitTokenStore.needToUpdate()) {
          final r = await meetings.updatePushRegistryApnsToken(
            addApnsDeviceToken: true,
            apnsDeviceToken: token,
          );
          switch (r) {
            case IsometrikSuccess():
              pushKitTokenStore.markSyncedFromNew();
            case IsometrikFailure():
              break;
          }
        }
      } else if (e.type == 'voipTokenInvalidated') {
        if (_skipIosCallKit) return;
        final last =
            pushKitTokenStore.lastSyncedToken ??
            pushKitTokenStore.newToken ??
            '';
        if (last.isNotEmpty) {
          await _meetings?.updatePushRegistryApnsToken(
            addApnsDeviceToken: false,
            apnsDeviceToken: last,
          );
        }
        pushKitTokenStore.clear();
      }
    });
  }

  /// Update logged-in user (mirrors Swift `updateUserId` / `updateUserToken`).
  ///
  /// PushKit/APNS VoIP credential is **not** passed here — native only receives `userId` + `userToken`.
  /// The device hex is PATCHed separately via `/chat/user` (`updatePushRegistryApnsToken`) once Dart has
  /// received `voipTokenUpdated` (including native replay after `registerForVoipPushes`); see
  /// `_attachNativeListeners`.
  Future<void> updateUserSession({
    required String userId,
    required String userToken,
  }) async {
    session.updateSession(userId: userId, userToken: userToken);
    _sessionExpiredNotified = false;
    meetingRouterContext.currentUserId = userId;
    await _invokeNativeBridgeIgnoringMissingPlugin(
      () => native.updateUserSession(userId: userId, userToken: userToken),
      debugLabel: 'updateUserSession',
    );
    if (!_skipIosCallKit &&
        pushKitTokenStore.needToUpdate() &&
        pushKitTokenStore.newToken != null) {
      final r = await meetings.updatePushRegistryApnsToken(
        addApnsDeviceToken: true,
        apnsDeviceToken: pushKitTokenStore.newToken!,
      );
      switch (r) {
        case IsometrikSuccess():
          pushKitTokenStore.markSyncedFromNew();
        case IsometrikFailure():
          break;
      }
    }
  }

  /// Swift `ISMMQTTManager.shared.connect(clientId:)` — `clientId` is the **user id**.
  Future<void> connectMqtt() async {
    if (mqtt.isBrokerConnected) return;
    final inFlight = _mqttConnectInFlight;
    if (inFlight != null) return inFlight;
    final last = _lastMqttConnectAttempt;
    if (last != null &&
        DateTime.now().difference(last) < _mqttConnectMinSpacing) {
      return;
    }
    _lastMqttConnectAttempt = DateTime.now();
    final future = _connectMqttNow();
    _mqttConnectInFlight = future;
    try {
      await future;
    } finally {
      if (identical(_mqttConnectInFlight, future)) {
        _mqttConnectInFlight = null;
      }
    }
  }

  static const Duration _mqttConnectMinSpacing = Duration(seconds: 3);
  Future<void>? _mqttConnectInFlight;
  DateTime? _lastMqttConnectAttempt;

  Future<void> _connectMqttNow() async {
    final cfg = session.configuration;
    final uid = session.userId;
    final did = session.deviceId;
    if (cfg == null || uid == null || did == null) {
      throw StateError('Missing configuration, userId, or deviceId for MQTT.');
    }
    try {
      await mqtt.connect(configuration: cfg, userClientId: uid, deviceId: did);
    } catch (e) {
      IsometrikLog.w(_tag, 'connectMqtt failed', e);
      rethrow;
    }
  }

  Future<void> disconnectMqtt() => mqtt.disconnect();

  /// Wire [meetingRouter] to [mqtt.meetingEvents] (Swift `handleTheMeetingEvents` pipeline).
  void attachMeetingRouterToMqtt() {
    meetingRouter.bind(mqtt);
  }

  void detachMeetingRouter() {
    meetingRouter.unbind();
  }

  /// Register for VoIP pushes (iOS PushKit). Skipped when [usesNativeCallKit] is false.
  Future<void> registerForVoipPushes() async {
    if (_skipIosCallKit) {
      IsometrikLog.d(_tag, 'registerForVoipPushes skipped (usePushKit=false)');
      return;
    }
    await _invokeNativeBridgeIgnoringMissingPlugin(
      native.registerForVoipPushes,
      debugLabel: 'registerForVoipPushes',
    );
  }

  /// Login — mirrors Example `ISMAuthViewModel.loginWith` + `/streaming/v2/user/authenticate`.
  Future<IsometrikResult<IsometrikAuthSession>> login({
    required String email,
    required String password,
  }) async {
    final r = await auth.authenticate(email: email, password: password);
    switch (r) {
      case IsometrikSuccess(:final data):
        await updateUserSession(userId: data.userId, userToken: data.userToken);
        return IsometrikSuccess(data);
      case IsometrikFailure(:final error):
        return IsometrikFailure(error);
    }
  }

  /// Register a new user (`POST /chat/user`). Upload the profile image
  /// first with [uploadUserProfileImage] and pass its URL in [request].
  Future<IsometrikResult<IsometrikDirectoryUser>> createUser(
    IsometrikCreateUserRequest request,
  ) => auth.createUser(request);

  static const int _profileImageMaxBytes = 10 * 1024 * 1024;
  static const Map<String, String> _profileImageExtensions = <String, String>{
    'image/jpeg': 'jpg',
    'image/jpg': 'jpg',
    'image/png': 'png',
    'image/gif': 'gif',
    'image/webp': 'webp',
  };

  /// Uploads a profile image through a presigned URL and returns its public
  /// URL (for [IsometrikCreateUserRequest.userProfileImageUrl]).
  ///
  /// [mimeType]: `image/jpeg`, `image/png`, `image/gif` or `image/webp`;
  /// at most 10 MB. Same rules as the web SDK.
  Future<IsometrikResult<String>> uploadUserProfileImage({
    required List<int> bytes,
    required String mimeType,
    required String userIdentifier,
  }) async {
    final type = mimeType.trim().toLowerCase();
    final extension = _profileImageExtensions[type];
    if (extension == null) {
      return const IsometrikFailure(
        IsometrikServerMessageError(
          'Profile image must be a JPG, PNG, GIF, or WebP file.',
        ),
      );
    }
    if (bytes.isEmpty || bytes.length > _profileImageMaxBytes) {
      return const IsometrikFailure(
        IsometrikServerMessageError(
          'Profile image must be non-empty and no larger than 10 MB.',
        ),
      );
    }
    final http = _http;
    if (http == null) {
      return const IsometrikFailure(IsometrikInvalidResponse());
    }
    final upload = await auth.getUserProfileUploadUrl(
      userIdentifier: userIdentifier.trim(),
      mediaExtension: extension,
    );
    switch (upload) {
      case IsometrikFailure(:final error):
        return IsometrikFailure(error);
      case IsometrikSuccess(:final data):
        if (data.presignedUrl.isEmpty || data.mediaUrl.isEmpty) {
          return const IsometrikFailure(
            IsometrikServerMessageError(
              'Isometrik did not return profile image upload URLs.',
            ),
          );
        }
        final put = await http.putBinary(
          data.presignedUrl,
          bytes,
          contentType: type == 'image/jpg' ? 'image/jpeg' : type,
        );
        return switch (put) {
          IsometrikFailure(:final error) => IsometrikFailure(error),
          IsometrikSuccess() => IsometrikSuccess(data.mediaUrl),
        };
    }
  }

  /// Clears a ringing incoming call before placing a new outgoing one so the
  /// callee does not see a second ring (e.g. iOS dismissed CallKit without
  /// declining, then tapped call again in chat).
  Future<void> _declineRingingIncomingBeforeNewOutgoing() async {
    final mid =
        _incomingCallId?.trim() ??
        meetingRouterContext.callDetailsMeetingId?.trim();
    if (mid == null || mid.isEmpty) return;
    if (_lastIncomingCallAnsweredMeetingId == mid) return;
    if (meetingRouterContext.outgoingCallPending &&
        meetingRouterContext.callDetailsMeetingId?.trim() == mid) {
      return;
    }
    final dartRinging = _isIncomingCallShown || _isRingingIncoming(mid);
    final nativeRinging =
        meetingRouterContext.nativeCallActive &&
        meetingRouterContext.uiMeetingId == null;
    if (!dartRinging && !nativeRinging) return;
    IsometrikLog.i(_tag, 'declining ringing incoming $mid before new outgoing');
    await rejectCallOnce(mid);
    try {
      await native.endCurrentCall(
        callId: mid,
        reason: IsometrikNativeEndReason.remoteEnded,
      );
    } catch (_) {}
    _resetRuntimeCallState(meetingId: mid);
  }

  /// Full outgoing flow: `createMeeting` → optional CallKit outgoing → schedule no-answer hangup.
  /// CallKit is skipped when [usesNativeCallKit] is false ([IsometrikCallConfiguration.usePushKit]).
  /// Mirrors Swift `ISMCallManager.createCall(callUser:conversationId:callType:)`.
  ///
  /// [meetingImageUrl] is sent as the meeting's `meetingImageUrl` (e.g. the
  /// caller's avatar). Null / blank falls back to
  /// [IsometrikCreateMeetingRequest.defaultMeetingImageUrl].
  Future<IsometrikResult<IsometrikMeeting>> createOutgoingCall({
    required String memberId,
    required IsometrikCallDisplayUser displayUser,
    String? conversationId,
    IsometrikLiveCallType callType = IsometrikLiveCallType.audioCall,
    String? meetingImageUrl,
  }) async {
    final deviceId = session.deviceId;
    final cfg = session.configuration;
    if (deviceId == null || cfg == null) {
      return const IsometrikFailure(IsometrikInvalidResponse());
    }
    final permissions = await ensureCallPermissions(
      hasVideo: callType == IsometrikLiveCallType.videoCall,
    );
    if (!permissions.isGranted) {
      return IsometrikFailure(
        IsometrikServerMessageError(
          permissions.message ?? 'Required call permissions are missing.',
        ),
      );
    }
    await _declineRingingIncomingBeforeNewOutgoing();
    var allowed = await _canMakeOutgoingNativeCall();
    if (!allowed && _isIncomingCallShown) {
      await _declineRingingIncomingBeforeNewOutgoing();
      allowed = await _canMakeOutgoingNativeCall();
    }
    if (!allowed) {
      return const IsometrikFailure(
        IsometrikServerMessageError('Already on another call.'),
      );
    }
    final body = IsometrikCreateMeetingRequest.forCallee(
      memberId: memberId,
      deviceId: deviceId,
      callType: callType,
      conversationId: conversationId,
      meetingImageUrl: meetingImageUrl,
    );
    final created = await meetings.createMeeting(
      body: body,
      onLateSuccess: _leaveAbandonedMeeting,
    );
    switch (created) {
      case IsometrikFailure(:final error):
        return IsometrikFailure(error);
      case IsometrikSuccess(:final data):
        final rtc = data.rtcToken;
        final mid = data.meetingId;
        if (rtc == null || mid == null) {
          return const IsometrikFailure(IsometrikInvalidResponse());
        }
        // Set outgoing context before native call start to avoid races where
        // incoming loopback events arrive while state is still unset.
        _markLocalOutgoingMeeting(mid);
        meetingRouterContext.callDetailsMeetingId = mid;
        meetingRouterContext.outgoingCallPending = true;
        meetingRouterContext.nativeCallActive = true;
        await _startOutgoingNativeCallIfEnabled(
          callee: displayUser,
          callId: mid,
          hasVideo: callType == IsometrikLiveCallType.videoCall,
          metadata: <String, dynamic>{'meetingId': mid},
        );
        // Swift `reportOutgoingCall` success: `callAnsweredByDeviceId = ISMDeviceId` so
        // multi-device MQTT (`joinRequestAccept` / `publishingStarted`) routes correctly.
        meetingRouterContext.callAnsweredByDeviceId = deviceId;
        await _scheduleNativeHangupIfEnabled(
          cfg.callHangupTimeOnNoAnswerSeconds,
        );
        return IsometrikSuccess(data);
    }
  }

  /// Creates a meeting with one or more members, then starts native CallKit (Swift `MeetingCreationViewController` + `startCall(with:callType:)`).
  ///
  /// [meetingImageUrl] is sent as the meeting's `meetingImageUrl` (e.g. the
  /// group photo). Null / blank falls back to
  /// [IsometrikCreateMeetingRequest.defaultMeetingImageUrl].
  Future<IsometrikResult<IsometrikMeeting>> createMeetingWithMembers({
    required List<String> memberIds,
    required String meetingDescription,
    IsometrikLiveCallType callType = IsometrikLiveCallType.videoCall,
    String? conversationId,
    String? meetingImageUrl,
  }) async {
    final deviceId = session.deviceId;
    final cfg = session.configuration;
    if (deviceId == null || cfg == null || memberIds.isEmpty) {
      return const IsometrikFailure(IsometrikInvalidResponse());
    }
    final permissions = await ensureCallPermissions(
      hasVideo: callType == IsometrikLiveCallType.videoCall,
    );
    if (!permissions.isGranted) {
      return IsometrikFailure(
        IsometrikServerMessageError(
          permissions.message ?? 'Required call permissions are missing.',
        ),
      );
    }
    await _declineRingingIncomingBeforeNewOutgoing();
    var allowed = await _canMakeOutgoingNativeCall();
    if (!allowed && _isIncomingCallShown) {
      await _declineRingingIncomingBeforeNewOutgoing();
      allowed = await _canMakeOutgoingNativeCall();
    }
    if (!allowed) {
      return const IsometrikFailure(
        IsometrikServerMessageError('Already on another call.'),
      );
    }
    final body = IsometrikCreateMeetingRequest(
      members: memberIds,
      deviceId: deviceId,
      customType: callType.apiValue,
      audioOnly: callType == IsometrikLiveCallType.audioCall,
      meetingDescription: meetingDescription.isEmpty
          ? 'NA'
          : meetingDescription,
      conversationId: conversationId,
      meetingImageUrl: meetingImageUrl,
    );
    // Group meetings are v2 ("public") meetings, as on the web SDK.
    final created = await meetings.createPublicMeeting(
      body: body,
      onLateSuccess: (m) => _leaveAbandonedMeeting(m, isPublic: true),
    );
    switch (created) {
      case IsometrikFailure(:final error):
        return IsometrikFailure(error);
      case IsometrikSuccess(:final data):
        final rtc = data.rtcToken;
        final mid = data.meetingId;
        if (rtc == null || mid == null) {
          return const IsometrikFailure(IsometrikInvalidResponse());
        }
        _markLocalOutgoingMeeting(mid);
        _publicMeetingIds.add(mid);
        if (memberIds.length > 1 ||
            data.isGroupMeeting ||
            callType == IsometrikLiveCallType.groupCall) {
          _groupMeetingIds.add(mid);
        }
        meetingRouterContext.callDetailsMeetingId = mid;
        meetingRouterContext.outgoingCallPending = true;
        meetingRouterContext.nativeCallActive = true;
        final firstMember = data.members?.isNotEmpty == true
            ? data.members!.first
            : null;
        final displayName = firstMember?.memberName ?? 'Call';
        await _startOutgoingNativeCallIfEnabled(
          callee: IsometrikCallDisplayUser(
            userId: firstMember?.memberId ?? mid,
            userName: displayName,
          ),
          callId: mid,
          hasVideo: callType != IsometrikLiveCallType.audioCall,
          metadata: <String, dynamic>{'meetingId': mid},
        );
        meetingRouterContext.callAnsweredByDeviceId = deviceId;
        await _scheduleNativeHangupIfEnabled(
          cfg.callHangupTimeOnNoAnswerSeconds,
        );
        return IsometrikSuccess(data);
    }
  }

  /// Join an existing meeting from the list (Swift `IsometrikCall.joinCall(meetingId:)`).
  ///
  /// [publicMeeting]: join a v2 meeting (`/meetings/v2/join` then
  /// `/meetings/v2/publish/start`, like the web SDK's `joinMeeting`) instead
  /// of accepting through `/meetings/v1/accept`. Meetings this SDK created or
  /// joined on v2 always use the v2 path.
  Future<IsometrikResult<IsometrikMeeting>> joinMeeting({
    required String meetingId,
    bool publicMeeting = false,
  }) async {
    final deviceId = session.deviceId;
    final cfg = session.configuration;
    if (deviceId == null || cfg == null) {
      return const IsometrikFailure(IsometrikInvalidResponse());
    }
    final permissions = await ensureCallPermissions(hasVideo: false);
    if (!permissions.isGranted) {
      return IsometrikFailure(
        IsometrikServerMessageError(
          permissions.message ?? 'Microphone permission is required.',
        ),
      );
    }
    final allowed = await _canMakeOutgoingNativeCall();
    if (!allowed) {
      return const IsometrikFailure(
        IsometrikServerMessageError('Already on another call.'),
      );
    }
    final usePublic = publicMeeting || isPublicMeeting(meetingId);
    final accepted = usePublic
        ? await _joinPublicMeeting(meetingId, deviceId)
        : await meetings.acceptCall(
            meetingId: meetingId,
            deviceId: deviceId,
            onLateSuccess: (m) =>
                _leaveAbandonedMeeting(m, meetingId: meetingId),
          );
    switch (accepted) {
      case IsometrikFailure(:final error):
        return IsometrikFailure(error);
      case IsometrikSuccess(:final data):
        final rtc = data.rtcToken;
        final mid = data.meetingId ?? meetingId;
        if (rtc == null) {
          return const IsometrikFailure(IsometrikInvalidResponse());
        }
        final displayName = _resolvePeerName(
          primary: data,
          fallback: 'Meeting',
        );
        final hasVideo =
            _resolveCallType(primary: data) != IsometrikLiveCallType.audioCall;
        _terminatedMeetings.remove(mid);
        if (usePublic) _publicMeetingIds.add(mid);
        if (data.isGroupMeeting) _groupMeetingIds.add(mid);
        // Context first, so MQTT events racing the native start are routed.
        meetingRouterContext.callDetailsMeetingId = mid;
        meetingRouterContext.outgoingCallPending = true;
        meetingRouterContext.nativeCallActive = true;
        await _startOutgoingNativeCallIfEnabled(
          callee: IsometrikCallDisplayUser(
            userId: data.initiatorIdentifier ?? mid,
            userName: displayName,
          ),
          callId: mid,
          hasVideo: hasVideo,
          metadata: <String, dynamic>{'meetingId': mid},
        );
        meetingRouterContext.callAnsweredByDeviceId = deviceId;
        await _scheduleNativeHangupIfEnabled(
          cfg.callHangupTimeOnNoAnswerSeconds,
        );
        return IsometrikSuccess(data);
    }
  }

  /// v2 join: membership (400 = already a member), then publish/start,
  /// filling fields the publish response leaves out from the meetings list.
  Future<IsometrikResult<IsometrikMeeting>> _joinPublicMeeting(
    String meetingId,
    String deviceId,
  ) async {
    final joined = await meetings.joinPublicMeeting(meetingId: meetingId);
    if (joined case IsometrikFailure(
      :final error,
    ) when _statusCodeOf(error) != 400) {
      return IsometrikFailure(error);
    }
    final listed = await meetings.getMeetings();
    final listedMeeting = switch (listed) {
      IsometrikSuccess(:final data) =>
        data.where((m) => m.meetingId == meetingId).firstOrNull,
      IsometrikFailure() => null,
    };
    final published = await meetings.startPublicPublishing(
      meetingId: meetingId,
      deviceId: deviceId,
    );
    switch (published) {
      case IsometrikFailure(:final error):
        return IsometrikFailure(error);
      case IsometrikSuccess(:final data):
        return IsometrikSuccess(
          IsometrikMeeting.fromJson(<String, dynamic>{
            ...?listedMeeting?.toJson(),
            ...data.toJson(),
            'meetingId': data.meetingId ?? meetingId,
          }),
        );
    }
  }

  static int? _statusCodeOf(IsometrikApiError error) => switch (error) {
    IsometrikHttpError(:final statusCode) => statusCode,
    IsometrikServerMessageError(:final statusCode) => statusCode,
    _ => null,
  };

  /// True for v2 ("public") meetings this SDK created or joined.
  bool isPublicMeeting(String? meetingId) {
    final mid = meetingId?.trim() ?? '';
    return mid.isNotEmpty && _publicMeetingIds.contains(mid);
  }

  /// Leave [meetingId] through the route of its kind (v1 or v2).
  Future<IsometrikResult<Null>> leaveMeeting({
    required String meetingId,
  }) async {
    final mid = meetingId.trim();
    final public = isPublicMeeting(mid);
    final r = public
        ? await meetings.leavePublicMeeting(meetingId: mid)
        : await meetings.leaveMeeting(meetingId: mid);
    if (public && r is IsometrikSuccess) _publicMeetingIds.remove(mid);
    return r;
  }

  /// Stop publishing but stay a member of [meetingId], so the user can rejoin
  /// (scheduled calls). v1 `/publish/stop`, or v2 for public meetings.
  /// See [IsometrikCallController.endCall] `keepMembership`.
  Future<IsometrikResult<Null>> stopPublishing({required String meetingId}) {
    final mid = meetingId.trim();
    return isPublicMeeting(mid)
        ? meetings.stopPublicPublishing(meetingId: mid)
        : meetings.stopPublishing(meetingId: mid);
  }

  /// LiveKit data topic for call signals in v2 meetings (shared with web).
  static const String publicCallControlTopic = 'isometrik.call.control.v1';

  /// Called by [IsometrikCallController] while its room is connected, so
  /// signals for a public meeting go over LiveKit data.
  void attachPublicSignalChannel(
    String meetingId,
    Future<void> Function(List<int> payload) send,
  ) {
    final mid = meetingId.trim();
    if (mid.isNotEmpty) _publicSignalChannels[mid] = send;
  }

  void detachPublicSignalChannel(String meetingId) {
    _publicSignalChannels.remove(meetingId.trim());
  }

  /// A [publicCallControlTopic] message from the room. Routed like the MQTT
  /// `messagePublished` event, for public meetings and for the current call
  /// (a web-created group accepted here through v1 still gets the
  /// creator's signals over LiveKit data).
  void handlePublicSignal(List<int> data, {String? participantIdentity}) {
    Map<String, dynamic>? payload;
    try {
      final decoded = jsonDecode(utf8.decode(data));
      if (decoded is Map<String, dynamic>) payload = decoded;
    } catch (_) {}
    if (payload == null) return;
    final mid = jsonString(payload['meetingId'])?.trim();
    final body = jsonString(payload['body']);
    final senderId = jsonString(payload['senderId']) ?? participantIdentity;
    if (mid == null || mid.isEmpty || body == null || senderId == null) return;
    final known =
        isPublicMeeting(mid) ||
        meetingRouterContext.callDetailsMeetingId == mid ||
        meetingRouterContext.uiMeetingId == mid;
    if (!known) return;
    meetingRouter.dispatch(
      IsometrikMeeting.fromJson(<String, dynamic>{
        'action': IsometrikMeetingAction.messagePublished.rawValue,
        'meetingId': mid,
        'body': body,
        'senderId': senderId,
      }),
    );
  }

  /// When callee accepts from CallKit / UI — mirrors `accpetCall`.
  Future<IsometrikResult<IsometrikMeeting>> acceptCall({
    required String meetingId,
  }) async {
    final deviceId = session.deviceId;
    if (deviceId == null) {
      return const IsometrikFailure(IsometrikInvalidResponse());
    }
    final r = await meetings.acceptCall(
      meetingId: meetingId,
      deviceId: deviceId,
      onLateSuccess: (m) => _leaveAbandonedMeeting(m, meetingId: meetingId),
    );
    switch (r) {
      case IsometrikSuccess():
        // Swift `CXAnswerCallAction`: `callAnsweredByDeviceId = ISMDeviceId`.
        meetingRouterContext.callAnsweredByDeviceId = deviceId;
      case IsometrikFailure():
        break;
    }
    return r;
  }

  /// Everyone invited to [meetingId], with join / leave state.
  Future<IsometrikResult<IsometrikMeetingMembersList>> fetchMeetingMembers({
    required String meetingId,
  }) => meetings.getMeetingMembers(meetingId: meetingId);

  /// Users who can still be added to [meetingId] (search with [searchTag]).
  Future<IsometrikResult<List<IsometrikEligibleMember>>>
  fetchEligibleMeetingMembers({
    required String meetingId,
    String? searchTag,
    int skip = 0,
    int limit = 20,
  }) => meetings.getEligibleMembers(
    meetingId: meetingId,
    searchTag: searchTag,
    skip: skip,
    limit: limit,
  );

  /// Adds [memberIds] to a running meeting; the backend rings them.
  Future<IsometrikResult<Null>> addMeetingMembers({
    required String meetingId,
    required List<String> memberIds,
  }) => meetings.addMeetingMembers(meetingId: meetingId, memberIds: memberIds);

  /// Mirrors `rejectCall`.
  Future<IsometrikResult<IsometrikMeeting>> rejectCall({
    required String meetingId,
  }) async {
    final deviceId = session.deviceId;
    if (deviceId == null) {
      return const IsometrikFailure(IsometrikInvalidResponse());
    }
    return meetings.rejectCall(meetingId: meetingId, deviceId: deviceId);
  }

  /// Idempotent wrapper for `leaveMeeting` to avoid duplicate terminal calls.
  ///
  /// A network or 5xx failure is retried once after
  /// [terminalActionRetryDelay]; if that fails too, the meeting is not
  /// remembered as ended, so a later end (or the native `callEnded` echo)
  /// tries again.
  Future<void> leaveMeetingOnce(String meetingId) => _terminalActionOnce(
    meetingId,
    label: 'leave',
    inFlight: _leaveInFlightMeetingIds,
    send: (mid) => leaveMeeting(meetingId: mid),
  );

  /// Idempotent wrapper for `rejectCall` to avoid duplicate terminal calls.
  /// Retries like [leaveMeetingOnce].
  Future<void> rejectCallOnce(String meetingId) => _terminalActionOnce(
    meetingId,
    label: 'reject',
    inFlight: _rejectInFlightMeetingIds,
    send: (mid) => rejectCall(meetingId: mid),
  );

  /// Wait before the single retry of a failed leave / reject.
  @visibleForTesting
  Duration terminalActionRetryDelay = const Duration(seconds: 3);

  Future<void> _terminalActionOnce(
    String meetingId, {
    required String label,
    required Set<String> inFlight,
    required Future<IsometrikResult<Object?>> Function(String mid) send,
  }) async {
    final normalized = meetingId.trim();
    if (normalized.isEmpty) return;
    // Already left / rejected here, or ended by the server.
    if (inFlight.contains(normalized) || isMeetingTerminated(normalized)) {
      return;
    }
    inFlight.add(normalized);
    // Marked before the request, so the native `callEnded` echo of this end
    // does not send a second one.
    _markTerminated(normalized);
    try {
      var r = await send(normalized);
      if (r case IsometrikFailure(:final error) when _isRetryable(error)) {
        IsometrikLog.w(_tag, '$label $normalized failed, retrying', error);
        await Future<void>.delayed(terminalActionRetryDelay);
        r = await send(normalized);
      }
      if (r case IsometrikFailure(:final error)) {
        IsometrikLog.w(_tag, '$label $normalized failed', error);
        if (_isRetryable(error)) _terminatedMeetings.remove(normalized);
      }
    } finally {
      inFlight.remove(normalized);
    }
  }

  /// The request may not have reached the server, so sending it again can
  /// help. Client errors (4xx, server messages) are final.
  static bool _isRetryable(IsometrikApiError error) => switch (error) {
    IsometrikNetworkError() => true,
    IsometrikHttpError(:final statusCode) =>
      statusCode >= 500 || statusCode == 429,
    _ => false,
  };

  /// A create / accept that timed out here still succeeded on the server:
  /// this device already gave up on the call, so leave it. Otherwise the
  /// other side keeps ringing (create) or sees a member who never arrives
  /// (accept).
  void _leaveAbandonedMeeting(
    IsometrikMeeting data, {
    String? meetingId,
    bool isPublic = false,
  }) {
    final mid = (data.meetingId ?? meetingId)?.trim();
    if (mid == null || mid.isEmpty) return;
    if (meetingRouterContext.callDetailsMeetingId?.trim() == mid) {
      // The call was picked up again in the meantime; leave it alone.
      return;
    }
    IsometrikLog.w(_tag, 'late success for abandoned call $mid, leaving');
    _markTerminated(mid);
    final leave = isPublic
        ? meetings.leavePublicMeeting(meetingId: mid)
        : meetings.leaveMeeting(meetingId: mid);
    unawaited(leave.then<void>((_) {}, onError: (Object _) {}));
  }

  /// Treat [meetingId] as a group call: one invitee declining no longer ends
  /// it. The SDK does this itself for calls it creates, rings or accepts as
  /// groups; [IsometrikCallController] calls it when a 1:1 call grows (people
  /// added, joined from a list).
  void registerGroupCall(String meetingId) {
    final mid = meetingId.trim();
    if (mid.isNotEmpty) _groupMeetingIds.add(mid);
  }

  /// Mirrors `startPublishing`.
  Future<IsometrikResult<IsometrikMeeting>> startPublishing({
    required String meetingId,
  }) async {
    final deviceId = session.deviceId;
    if (deviceId == null) {
      return const IsometrikFailure(IsometrikInvalidResponse());
    }
    if (isPublicMeeting(meetingId)) {
      return meetings.startPublicPublishing(
        meetingId: meetingId,
        deviceId: deviceId,
      );
    }
    return meetings.startPublishing(meetingId: meetingId, deviceId: deviceId);
  }

  /// Mirrors `publishMessage` with string body (use [IsometrikPublishMessage] raw values).
  Future<IsometrikResult<Null>> publishMeetingMessage({
    required String meetingId,
    required String messageBody,
  }) async {
    final deviceId = session.deviceId;
    if (deviceId == null) {
      return const IsometrikFailure(IsometrikInvalidResponse());
    }
    // Public (v2) meetings signal over LiveKit data, like the web SDK. Before
    // the room is up there is no channel yet: fall back to REST.
    final channel = isPublicMeeting(meetingId)
        ? _publicSignalChannels[meetingId.trim()]
        : null;
    final senderId = session.userId;
    if (channel != null && senderId != null) {
      try {
        await channel(
          utf8.encode(
            jsonEncode(<String, String>{
              'meetingId': meetingId,
              'body': messageBody,
              'senderId': senderId,
            }),
          ),
        );
        return const IsometrikSuccess<Null>(null);
      } catch (e) {
        IsometrikLog.w(_tag, 'public signal failed, using REST', e);
      }
    }
    return meetings.publishMessage(
      meetingId: meetingId,
      deviceId: deviceId,
      messageBody: messageBody,
    );
  }

  /// Same REST bodies as Swift `ISMLiveCallView` + `ISMExpandableCallControlsViewDelegate` MQTT publish helpers.
  Future<IsometrikResult<Null>> publishVideoUpgradeRequest({
    required String meetingId,
  }) {
    return publishMeetingMessage(
      meetingId: meetingId,
      messageBody: IsometrikPublishMessage.requestToSwitchToVideoCall.rawValue,
    );
  }

  Future<IsometrikResult<Null>> publishVideoUpgradeAccepted({
    required String meetingId,
  }) {
    return publishMeetingMessage(
      meetingId: meetingId,
      messageBody:
          IsometrikPublishMessage.requestToSwitchToVideoCallAccepted.rawValue,
    );
  }

  /// The requester withdrew a pending [publishVideoUpgradeRequest].
  Future<IsometrikResult<Null>> publishVideoUpgradeCancelled({
    required String meetingId,
  }) {
    return publishMeetingMessage(
      meetingId: meetingId,
      messageBody:
          IsometrikPublishMessage.requestToSwitchToVideoCallCancelled.rawValue,
    );
  }

  Future<IsometrikResult<Null>> publishVideoUpgradeRejected({
    required String meetingId,
  }) {
    return publishMeetingMessage(
      meetingId: meetingId,
      messageBody:
          IsometrikPublishMessage.requestToSwitchToVideoCallRejected.rawValue,
    );
  }

  /// Report incoming call from decoded PushKit / MQTT payload — mirrors `reportIncomingCall(callDetails:)`.
  ///
  /// When [skipNativeCallKitReport] is true (iOS PushKit already reported to CallKit),
  /// skips [native.reportIncomingCall] but still runs hangup scheduling and MQTT
  /// `callRinging` publish so behavior matches the Dart-initiated path.
  ///
  /// When [usesNativeCallKit] is false, no CallKit methods run; state tracking and MQTT
  /// `callRinging` publish still apply so the host app can show [IsometrikCallPage].
  Future<void> reportIncomingCallFromMeeting(
    IsometrikMeeting meeting, {
    bool skipNativeCallKitReport = false,
  }) async {
    final mid = meeting.meetingId?.trim();
    if (mid == null || mid.isEmpty) {
      IsometrikLog.w(
        _tag,
        'reportIncomingCallFromMeeting skipped: missing meetingId '
        '(keys=${meeting.toJson().keys.toList()})',
      );
      return;
    }

    if (_isLikelyLocalOutgoingLoopback(mid)) {
      IsometrikLog.d(
        _tag,
        'ignoring likely local outgoing loopback for mid=$mid',
      );
      return;
    }

    // Ignore self-originated incoming payloads (can happen when push/socket
    // fan-out includes local actor). Without this, caller side may show
    // CallKit "End & Accept" for its own outgoing call.
    if (_isSelfOriginated(meeting)) {
      IsometrikLog.d(_tag, 'ignoring self-originated incoming for mid=$mid');
      return;
    }

    // If another call is already active and this is a different meeting, keep
    // a snapshot so we can support call waiting:
    // - accept new -> leave previous call
    // - decline new -> continue previous call.
    final activeMid = meetingRouterContext.callDetailsMeetingId?.trim();
    // During outgoing dialing/connecting phase, ignore incoming only when it
    // is for the same meeting id (loopback). This prevents caller-side
    // CallKit "End & Accept" while still allowing true call-waiting for a
    // different meeting.
    if (meetingRouterContext.outgoingCallPending &&
        activeMid != null &&
        activeMid == mid) {
      IsometrikLog.d(
        _tag,
        'ignoring incoming loopback while outgoing pending '
        '(mid=$mid)',
      );
      return;
    }

    // Ignore duplicate incoming for the same already-active meeting.
    if (meetingRouterContext.nativeCallActive &&
        activeMid != null &&
        activeMid == mid) {
      IsometrikLog.d(_tag, 'ignoring duplicate incoming for active mid=$mid');
      return;
    }

    if (meetingRouterContext.nativeCallActive &&
        activeMid != null &&
        activeMid != mid) {
      _captureCallWaitingSnapshotIfNeeded(activeMid);
    }

    // Enforce single incoming UI across duplicates ( PushKit + MQTT meetingCreated).
    if (_isIncomingCallShown) {
      if (_incomingCallId == mid) {
        // Same call: keep pending meeting updated, but don't re-report UI.
        _pendingIncomingMeeting = _mergeIncomingPendingDetail(
          meeting,
          _pendingIncomingMeeting,
        );
        meetingRouterContext.callDetailsMeetingId = mid;
        return;
      }
      // FCM/notification may have rung while Dart still held a stale incoming
      // flag (e.g. prior ring ended without `incomingCallClosed` in this isolate).
      IsometrikLog.w(
        _tag,
        'replacing stale incoming $_incomingCallId with new mid=$mid',
      );
      _resetRuntimeCallState(meetingId: _incomingCallId);
    }

    if (_reportedIncomingMeetingIds.contains(mid)) {
      IsometrikLog.d(
        _tag,
        'reportIncomingCallFromMeeting skipped duplicate mid=$mid',
      );
      return;
    }

    _reportedIncomingMeetingIds.add(mid);
    // Ringing again (e.g. re-added to a group call): a decline must reach the
    // server again.
    _terminatedMeetings.remove(mid);
    _incomingRingStartedAt[mid] = DateTime.now();
    if (_isGroupCall(primary: meeting)) _groupMeetingIds.add(mid);
    _isIncomingCallShown = true;
    _incomingCallId = mid;
    _lastIncomingCallAnsweredMeetingId = null;
    _lastIncomingCallEndedMeetingId = null;
    _pendingIncomingMeeting = _mergeIncomingPendingDetail(
      meeting,
      _pendingIncomingMeeting,
    );
    meetingRouterContext.callDetailsMeetingId = mid;
    meetingRouterContext.outgoingCallPending = false;
    meetingRouterContext.nativeCallActive = true;
    meetingRouterContext.callAnsweredByDeviceId = null;
    var nativeAlreadyRinging = false;
    try {
      if (!_skipIosCallKit && !skipNativeCallKitReport) {
        final report = await native.reportIncomingCall(
          callerName: _resolveIncomingCallerName(meeting: meeting),
          callId: mid,
          hasVideo: meeting.indicatesVideoCall,
          // Native only needs display fields — never hand it the RTC token.
          metadata: <String, dynamic>{
            ...meeting.toJson()..remove('rtcToken'),
            'isGroupCall': _isGroupCall(primary: meeting),
          },
        );
        nativeAlreadyRinging = report.alreadyRinging || report.skippedGroupCall;
      }
      final cfg = session.configuration;
      // Android: a call another engine already rang (FCM) has its no-answer
      // timer running natively; restarting it would ring longer than set.
      final nativeTimerRunning =
          (skipNativeCallKitReport || nativeAlreadyRinging) &&
          defaultTargetPlatform == TargetPlatform.android;
      if (cfg != null && !nativeTimerRunning) {
        await _scheduleNativeHangupIfEnabled(
          cfg.callHangupTimeOnNoAnswerSeconds,
        );
      }
      // Show the in-app incoming screen when the host is actually visible.
      // When native is already ringing (FCM / notification), wait for
      // [syncAndroidIncomingCallUiForLifecycle] on resume — avoids killing the
      // foreground service with `setInAppIncomingUi(true)` while backgrounded.
      if (_showsInAppIncoming && !nativeAlreadyRinging) {
        if (!_androidInAppIncoming || _hostForegroundForInAppIncoming) {
          _presentInAppIncoming(meeting, mid);
        }
      } else if (_showsInAppIncoming &&
          nativeAlreadyRinging &&
          !_androidInAppIncoming &&
          inAppIncomingCall.value?.meetingId != mid) {
        _presentInAppIncoming(meeting, mid);
      }
      if (_androidInAppIncoming && nativeAlreadyRinging) {
        unawaited(syncAndroidIncomingCallUiForLifecycle());
      }
      // Swift: after incoming CallKit succeeds, `publishMessage(.callRingingMessage)`.
      final did = session.deviceId;
      if (did != null) {
        await meetings.publishMessage(
          meetingId: mid,
          deviceId: did,
          messageBody: IsometrikPublishMessage.callRinging.rawValue,
        );
      }
    } catch (e) {
      IsometrikLog.e(_tag, 'reportIncomingCallFromMeeting failed mid=$mid', e);
      _reportedIncomingMeetingIds.remove(mid);
      _isIncomingCallShown = false;
      _incomingCallId = null;
      _pendingIncomingMeeting = null;
      meetingRouterContext.nativeCallActive = false;
      meetingRouterContext.callDetailsMeetingId = null;
      rethrow;
    }
  }

  /// Decode VoIP push payload map (from [IsometrikNativeCallEvent] `incomingVoipPush`) to [IsometrikMeeting].
  static IsometrikMeeting? meetingFromVoipPayload(
    Map<String, dynamic> payload,
  ) {
    try {
      return IsometrikMeeting.fromJson(Map<String, dynamic>.from(payload));
    } catch (e) {
      IsometrikLog.d(
        _tag,
        'meetingFromVoipPayload parse failed: $e. '
        'keys=${payload.keys.toList()}',
      );
      return null;
    }
  }

  /// Decodes an incoming-call push sent as an FCM **data** message.
  ///
  /// FCM data values are strings, so JSON values (`members`, `user`, or a
  /// `payload` / `data` / `meeting` object wrapping the meeting) are decoded
  /// first. The keys are the VoIP payload's: `meetingId` (or `callId`), a
  /// caller name, `customType` / `audioOnly` / `hasVideo`, `members`,
  /// `createdBy`. Returns `null` without a meeting id.
  static IsometrikMeeting? meetingFromPushData(Map<String, dynamic> data) {
    Object? decode(Object? v) {
      if (v is! String) return v;
      final t = v.trim();
      if (!t.startsWith('{') && !t.startsWith('[')) return v;
      try {
        return jsonDecode(t);
      } catch (_) {
        return v;
      }
    }

    final flat = <String, dynamic>{
      for (final e in data.entries) e.key: decode(e.value),
    };
    for (final key in const <String>['payload', 'data', 'meeting']) {
      final inner = flat[key];
      if (inner is! Map) continue;
      flat.remove(key);
      flat.addAll(<String, dynamic>{
        for (final e in inner.entries) '${e.key}': decode(e.value),
      });
    }
    final mid =
        (flat['meetingId'] ??
                flat['callId'] ??
                flat['call_id'] ??
                flat['meeting_id'] ??
                flat['roomId'])
            ?.toString()
            .trim();
    if (mid == null || mid.isEmpty) return null;
    return meetingFromVoipPayload(flat);
  }

  /// Android: rings for an incoming-call push (an FCM **data** message, high
  /// priority), also when the app was in the background or killed.
  ///
  /// Your app owns Firebase (`google-services.json`, `firebase_messaging`,
  /// sending the push); pass each message's `data` here, from
  /// `FirebaseMessaging.onBackgroundMessage` and `FirebaseMessaging.onMessage`.
  /// See INTEGRATION.md §6.2.
  ///
  /// - The call rings with the incoming-call notification (Answer / Decline,
  ///   full-screen on the lock screen). Answer opens the app and continues
  ///   like any incoming call: [enableAutoCallHandling]'s `onShowCallPage`
  ///   gets the controller.
  /// - A push whose `action` is `meetingEndedDueToNoUserPublishing` (the
  ///   caller hung up) stops the ringing.
  /// - In the background isolate, [initialize] and [updateUserSession] first
  ///   if you can: the caller then sees "Ringing", and Decline reaches the
  ///   server at once. Without them, Decline is sent when the app next starts.
  /// - The returned future completes once the phone rings (and the caller
  ///   was told), not when the call ends: firebase_messaging handles one
  ///   background message at a time, and the caller's cancel push must not
  ///   wait behind this one.
  ///
  /// Returns `false` when [data] is not a call, and on iOS (calls arrive
  /// through PushKit there).
  Future<bool> handleIncomingCallPush(Map<String, dynamic> data) async {
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    final meeting = meetingFromPushData(data);
    final mid = meeting?.meetingId?.trim();
    if (meeting == null || mid == null || mid.isEmpty) return false;

    if (meeting.meetingAction == IsometrikMeetingAction.meetingEnded) {
      IsometrikLog.d(_tag, 'push — call $mid ended by the caller');
      if (_autoMqttSub != null && _isRingingIncoming(mid)) {
        // Same as the MQTT end: logs the missed call and stops ringing.
        await _handleAutoMqttEvent(
          IsometrikRoutedMeetingEnded(meeting: meeting),
        );
      } else {
        _markTerminated(mid);
        try {
          await native.endCurrentCall(
            callId: mid,
            reason: IsometrikNativeEndReason.remoteEnded,
          );
        } catch (e) {
          IsometrikLog.w(_tag, 'push — could not end $mid', e);
        }
      }
      return true;
    }

    // Ended already (the end push or MQTT came first).
    if (isMeetingTerminated(mid)) return true;
    if (_isRingingIncoming(mid)) {
      IsometrikLog.d(_tag, 'push — already ringing $mid');
      return true;
    }
    if (_reportedIncomingMeetingIds.contains(mid)) {
      IsometrikLog.d(_tag, 'push — duplicate incoming $mid');
      return true;
    }

    if (_autoNativeSub != null) {
      // The app is running with auto handling: same path as MQTT, which
      // dedupes when both deliver the call.
      try {
        await reportIncomingCallFromMeeting(meeting);
      } catch (e) {
        IsometrikLog.e(_tag, 'push — could not ring $mid', e);
      }
      return true;
    }
    await _ringFromBackgroundPush(meeting, mid);
    return true;
  }

  /// FCM background isolate: no MQTT, maybe no session. Rings natively; the
  /// app's UI isolate takes the call over whenever it runs (native
  /// `incomingVoipPush`). Returns once it rings: firebase_messaging runs one
  /// background message at a time, so waiting here would hold back the
  /// caller's cancel push. Decline and no answer are still seen here
  /// afterwards (the isolate lives as long as the process).
  Future<void> _ringFromBackgroundPush(
    IsometrikMeeting meeting,
    String mid,
  ) async {
    if (_isSelfOriginated(meeting)) return;
    if (!_pushRinging.add(mid)) return; // Same push delivered twice.
    final deviceId = session.deviceId;
    final canUseRest =
        _meetings != null && session.hasSession && deviceId != null;
    final ringSeconds = configuration?.callHangupTimeOnNoAnswerSeconds ?? 60;

    StreamSubscription<IsometrikNativeCallEvent>? sub;
    Timer? expiry;
    void finish() {
      expiry?.cancel();
      unawaited(sub?.cancel());
      _pushRinging.remove(mid);
    }

    sub = native.events.listen((IsometrikNativeCallEvent e) {
      if (e.payload['callId']?.toString().trim() != mid) return;
      switch (e.type) {
        case 'callEnded':
          finish();
          final reason = e.payload['reason']?.toString();
          // Declined, or rang out, while no UI isolate took the call: tell
          // the server from here so the caller stops ringing.
          if (canUseRest && (reason == 'local' || reason == 'unanswered')) {
            unawaited(rejectCallOnce(mid));
          }
        case 'callAnswered' || 'incomingCallClosed':
          finish();
      }
    });
    // Native ends the call at the no-answer time; this only stops listening
    // if that event never comes.
    expiry = Timer(
      Duration(milliseconds: (ringSeconds * 1000).round() + 15000),
      finish,
    );
    try {
      await native.reportIncomingCall(
        callerName: _resolveIncomingCallerName(meeting: meeting),
        callId: mid,
        hasVideo: meeting.indicatesVideoCall,
        // Native only needs display fields — never hand it the RTC token.
        metadata: <String, dynamic>{
          ...meeting.toJson()..remove('rtcToken'),
          'isGroupCall': _isGroupCall(primary: meeting),
          // Native starts the no-answer timer with it, only if the call was
          // not ringing already (no restart when MQTT also delivered it).
          'ringSeconds': ringSeconds,
        },
      );
    } catch (e) {
      IsometrikLog.e(_tag, 'push — could not ring $mid', e);
      finish();
      return;
    }
    if (canUseRest) {
      // Awaited: the background handler (and the process) stays up for it.
      final r = await meetings.publishMessage(
        meetingId: mid,
        deviceId: deviceId,
        messageBody: IsometrikPublishMessage.callRinging.rawValue,
      );
      if (r case IsometrikFailure(:final error)) {
        IsometrikLog.w(_tag, 'push — "ringing" not sent for $mid', error);
      }
    }
  }

  /// Calls rung by [handleIncomingCallPush] in this (background) isolate.
  final Set<String> _pushRinging = <String>{};

  /// The local user started [meeting] (push / socket fan-out can include the
  /// caller's own devices).
  bool _isSelfOriginated(IsometrikMeeting meeting) {
    final localUserId = meetingRouterContext.currentUserId?.trim();
    if (localUserId == null || localUserId.isEmpty) return false;
    final actor =
        (meeting.createdBy ??
                meeting.userId ??
                meeting.initiatorIdentifier ??
                meeting.senderId)
            ?.trim();
    return actor == localUserId;
  }

  /// Mark outgoing as connected — mirrors `startTheCall()`.
  Future<void> markOutgoingConnected() async {
    meetingRouterContext.outgoingCallPending = false;
    await _reportOutgoingConnectedNativeIfEnabled();
  }

  /// End native call + cancel hangup — mirrors `endCall` / disconnect.
  ///
  /// [reason] tells CallKit why the call ended so iOS Recents shows it as
  /// missed / answered elsewhere / etc. Anything other than
  /// [IsometrikNativeEndReason.local] means the meeting is already over on
  /// the server, so the native `callEnded` echo sends no leave / reject.
  ///
  /// Pass [meetingId] when ending a specific call: if it is no longer the
  /// active one (e.g. the previous call after "End & Accept"), only its native
  /// session ends and the runtime state of the new call is left alone.
  Future<void> endNativeCall({
    IsometrikNativeEndReason reason = IsometrikNativeEndReason.local,
    String? meetingId,
  }) async {
    final currentMid = meetingRouterContext.callDetailsMeetingId;
    final target = meetingId?.trim();
    final current = currentMid?.trim();
    if (target != null &&
        target.isNotEmpty &&
        current != null &&
        current.isNotEmpty &&
        target != current) {
      if (reason != IsometrikNativeEndReason.local) _markTerminated(target);
      if (target == _callWaitingPreviousMeetingId?.trim()) {
        // The call that was on hold behind a ringing one is over; there is
        // nothing to return to when the ringing call ends.
        _clearCallWaitingSnapshot();
      }
      if (!_skipIosCallKit) {
        await native.endCurrentCall(callId: target, reason: reason);
      }
      return;
    }
    if (reason != IsometrikNativeEndReason.local) {
      _markTerminated(currentMid);
    }
    await _endNativeCallKitSessionIfEnabled(reason);
    _resetRuntimeCallState(meetingId: currentMid);
  }

  void _resetRuntimeCallState({
    String? meetingId,
    bool clearAllReportedIncomingIds = false,
  }) {
    meetingRouterContext.outgoingCallPending = false;
    meetingRouterContext.nativeCallActive = false;
    meetingRouterContext.callDetailsMeetingId = null;
    meetingRouterContext.uiMeetingId = null;
    meetingRouterContext.callAnsweredByDeviceId = null;

    _isIncomingCallShown = false;
    _incomingCallId = null;
    _clearInAppIncoming();
    _pendingIncomingMeeting = null;
    _lastIncomingCallAnsweredMeetingId = null;
    _lastIncomingCallEndedMeetingId = null;
    _incomingAcceptInProgressMeetingId = null;
    _incomingAcceptStartedAt = null;
    _lastServerEndedMeetingId = null;
    _clearCallWaitingSnapshot();
    _waitingCallAcceptInProgressMeetingId = null;
    _waitingCallAcceptStartedAt = null;
    _lastLocalOutgoingMeetingId = null;
    _lastLocalOutgoingAt = null;
    _leaveInFlightMeetingIds.clear();
    _rejectInFlightMeetingIds.clear();

    if (clearAllReportedIncomingIds) {
      _reportedIncomingMeetingIds.clear();
      return;
    }
    final normalized = meetingId?.trim();
    if (normalized != null && normalized.isNotEmpty) {
      _reportedIncomingMeetingIds.remove(normalized);
    }
  }

  void _captureCallWaitingSnapshotIfNeeded(String previousMeetingId) {
    if (_hasCallWaitingSnapshot) return;
    _hasCallWaitingSnapshot = true;
    _callWaitingPreviousMeetingId = previousMeetingId;
    _callWaitingPreviousUiMeetingId = meetingRouterContext.uiMeetingId;
    _callWaitingPreviousAnsweredDeviceId =
        meetingRouterContext.callAnsweredByDeviceId;
  }

  void _clearCallWaitingSnapshot() {
    _hasCallWaitingSnapshot = false;
    _callWaitingPreviousMeetingId = null;
    _callWaitingPreviousUiMeetingId = null;
    _callWaitingPreviousAnsweredDeviceId = null;
  }

  void _scheduleWaitingAcceptGuardCleanup(String acceptedMeetingId) {
    unawaited(
      Future<void>.delayed(const Duration(seconds: 16), () {
        final waitingMid = _waitingCallAcceptInProgressMeetingId?.trim();
        final startedAt = _waitingCallAcceptStartedAt;
        if (waitingMid == null || waitingMid.isEmpty) return;
        if (waitingMid != acceptedMeetingId) return;
        if (startedAt == null) return;
        // Keep protection window for iOS End&Accept races, then always clear
        // to avoid stale waiting-call state when publish events are filtered.
        if (DateTime.now().difference(startedAt) >=
            const Duration(seconds: 12)) {
          _clearCallWaitingSnapshot();
          _waitingCallAcceptInProgressMeetingId = null;
          _waitingCallAcceptStartedAt = null;
        }
      }),
    );
  }

  /// Logout: invalidate PushKit token on server, disconnect MQTT, clear session.
  Future<void> logout() async {
    // Requests sent while logging out (push token removal) may 401 with an
    // old token; that is not a session expiry the host should react to.
    _sessionExpiredNotified = true;
    detachMeetingRouter();
    meetingRouterContext.reset();
    await disconnectMqtt();
    _earlyCallEvents.clear();
    _terminatedMeetings.clear();
    _incomingRingStartedAt.clear();
    _loggedMeetings.clear();
    _groupMeetingIds.clear();
    _publicMeetingIds.clear();
    _publicSignalChannels.clear();
    final t = pushKitTokenStore.lastSyncedToken ?? pushKitTokenStore.newToken;
    if (t != null && t.isNotEmpty) {
      await _meetings?.updatePushRegistryApnsToken(
        addApnsDeviceToken: false,
        apnsDeviceToken: t,
      );
    }
    pushKitTokenStore.clear();
    final shouldUnregisterVoip = usesNativeCallKit;
    session.clearSession();
    if (shouldUnregisterVoip) {
      await _invokeNativeBridgeIgnoringMissingPlugin(
        native.unregisterVoipToken,
        debugLabel: 'unregisterVoipToken',
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Auto call handling — "batteries-included" mode
  // ---------------------------------------------------------------------------

  /// Enable automatic call handling: global MQTT → optional CallKit side effects,
  /// incoming call detection (PushKit when [usesNativeCallKit], else MQTT-only state),
  /// and auto-navigation.
  ///
  /// Mirrors Swift `ISMCallManager` + `MQTT+ISMCall.swift` global routing
  /// that the example app previously wired up manually.
  ///
  /// [onShowCallPage] is invoked when the SDK needs the call page displayed
  /// (e.g. incoming call accepted via CallKit). The callback receives a
  /// pre-configured [IsometrikCallController] to pass to [IsometrikCallPage].
  ///
  /// [triggerPermissionsOnIncomingAccept] controls whether SDK preflights
  /// microphone/camera permissions right after incoming call acceptance.
  ///
  /// Call after [attachMeetingRouterToMqtt].
  ///
  /// [onShowIncomingCall] is invoked when a call rings and the app shows its
  /// own incoming screen: push [IsometrikIncomingCallPage] (it closes itself
  /// when the call stops ringing).
  /// - iOS with `usePushKit: false` ([usesInAppIncomingUi]): required, there
  ///   is no system UI; without it such calls ring silently.
  /// - Android: optional. With it, a ringing call gets the full incoming
  ///   screen (WhatsApp style) and the notification stays silent while the app
  ///   is in front; without it, calls ring as a notification only.
  void enableAutoCallHandling({
    required void Function(IsometrikCallController controller) onShowCallPage,
    void Function(IsometrikIncomingCall call)? onShowIncomingCall,
    bool triggerPermissionsOnIncomingAccept = true,
  }) {
    _onShowCallPage = onShowCallPage;
    _onShowIncomingCall = onShowIncomingCall;
    _triggerPermissionsOnIncomingAccept = triggerPermissionsOnIncomingAccept;

    _autoMqttSub?.cancel();
    _autoMqttSub = meetingRouter.events.listen(_handleAutoMqttEvent);

    _autoNativeSub?.cancel();
    _autoNativeSub = native.events.listen(_handleAutoNativeEvent);
    unawaited(_drainEarlyCallEvents());
  }

  /// Replays [_earlyCallEvents] in arrival order (killed-state Accept).
  Future<void> _drainEarlyCallEvents() async {
    final now = DateTime.now();
    final queued = _earlyCallEvents
        .where((q) => now.difference(q.receivedAt) <= _earlyCallEventMaxAge)
        .map((q) => q.event)
        .toList();
    _earlyCallEvents.clear();
    for (final e in queued) {
      IsometrikLog.d(_tag, 'replaying early native event ${e.type}');
      await _handleAutoNativeEvent(e);
    }
  }

  /// After Android resume: clear stuck incoming flags and let the host
  /// re-connect call MQTT (chat MQTT is separate).
  void refreshCallSignalingOnAppResume() {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    if (_onShowCallPage == null) return;
    if (_isIncomingCallShown &&
        !meetingRouterContext.nativeCallActive &&
        inAppIncomingCall.value == null &&
        (meetingRouterContext.callDetailsMeetingId == null ||
            meetingRouterContext.callDetailsMeetingId == _incomingCallId)) {
      _resetRuntimeCallState(meetingId: _incomingCallId);
    }
    _pushRinging.clear();
    unawaited(syncAndroidIncomingCallUiForLifecycle());
  }

  /// Android: one incoming surface — notification when backgrounded, in-app
  /// full screen when resumed (dismisses the heads-up).
  Future<void> syncAndroidIncomingCallUiForLifecycle() async {
    if (!_androidInAppIncoming) return;
    final mid = _incomingCallId?.trim();
    if (mid == null || mid.isEmpty || !_isIncomingCallShown) {
      if (inAppIncomingCall.value != null) inAppIncomingCall.value = null;
      return;
    }
    final meeting = _pendingIncomingMeeting;
    if (meeting == null) return;

    if (!_hostForegroundForInAppIncoming) {
      await native.setInAppIncomingUi(enabled: false);
      return;
    }

    if (inAppIncomingCall.value?.meetingId != mid) {
      _presentInAppIncoming(meeting, mid);
      return;
    }
    await native.setInAppIncomingUi(enabled: true);
  }

  /// Android: user left the app while an incoming call rings — allow the
  /// notification / foreground service path again.
  Future<void> onHostLifecycleBackgroundForIncoming() async {
    if (!_androidInAppIncoming) return;
    if (!_isIncomingCallShown && inAppIncomingCall.value == null) return;
    await native.setInAppIncomingUi(enabled: false);
  }

  /// Disable automatic call handling; host app resumes manual control.
  void disableAutoCallHandling() {
    _autoMqttSub?.cancel();
    _autoMqttSub = null;
    _autoNativeSub?.cancel();
    _autoNativeSub = null;
    _onShowCallPage = null;
    _onShowIncomingCall = null;
    _clearInAppIncoming();
    if (defaultTargetPlatform == TargetPlatform.android) {
      unawaited(native.setInAppIncomingUi(enabled: false));
    }
  }

  Future<void> _handleAutoMqttEvent(IsometrikRoutedMeetingEvent e) async {
    switch (e) {
      case IsometrikRoutedMeetingEnded():
        final endedMid = e.meeting.meetingId?.trim();
        final rawEndAction = (e.meeting.action ?? '').trim();
        if (endedMid != null &&
            endedMid.isNotEmpty &&
            _groupMeetingIds.contains(endedMid)) {
          final hostStillRinging =
              meetingRouterContext.outgoingCallPending &&
              meetingRouterContext.callDetailsMeetingId?.trim() == endedMid;
          final inviteeStillRinging = _isRingingIncoming(endedMid);
          // Group ring: one invitee declining can make the server emit
          // no-user-publishing or rejection-by-all before others answer.
          if (rawEndAction == 'meetingEndedDueToNoUserPublishing' &&
              (hostStillRinging || inviteeStillRinging)) {
            IsometrikLog.d(
              _tag,
              'auto-handler — ignore spurious group ring end ($rawEndAction) $endedMid',
            );
            return;
          }
          if (rawEndAction == 'meetingEndedDueToRejectionByAll' &&
              hostStillRinging) {
            IsometrikLog.d(
              _tag,
              'auto-handler — ignore rejection-by-all while host still ringing $endedMid',
            );
            return;
          }
        }
        final waitingPreviousMid = _callWaitingPreviousMeetingId?.trim();
        final waitingAcceptMid = _waitingCallAcceptInProgressMeetingId?.trim();
        final waitingTransitionActive =
            waitingPreviousMid != null &&
            waitingPreviousMid.isNotEmpty &&
            waitingAcceptMid != null &&
            waitingAcceptMid.isNotEmpty;
        if (waitingTransitionActive &&
            (endedMid == null ||
                endedMid.isEmpty ||
                endedMid == waitingPreviousMid)) {
          // During iOS End&Accept, MQTT for previous call can arrive after new
          // call is accepted. Ignore ambiguous/previous end signals so they
          // never tear down the newly accepted call.
          return;
        }
        IsometrikLog.d(_tag, 'auto-handler — meeting ended $endedMid');
        _lastServerEndedMeetingId = endedMid;
        _markTerminated(endedMid);
        if (endedMid != null && _isRingingIncoming(endedMid)) {
          // The caller hung up before this device answered.
          _logUnansweredIncoming(endedMid, IsometrikCallEndReason.missed);
          if (_hasCallWaitingSnapshot) {
            await _endRingingWaitingCall(
              endedMid,
              IsometrikNativeEndReason.remoteEnded,
            );
            return;
          }
        }
        await endNativeCall(
          reason: IsometrikNativeEndReason.remoteEnded,
          meetingId: endedMid,
        );
      case IsometrikRoutedMemberLeftOrRejected():
        final leftMid = e.meeting.meetingId?.trim();
        final waitingPreviousMid = _callWaitingPreviousMeetingId?.trim();
        final waitingAcceptMid = _waitingCallAcceptInProgressMeetingId?.trim();
        final waitingTransitionActive =
            waitingPreviousMid != null &&
            waitingPreviousMid.isNotEmpty &&
            waitingAcceptMid != null &&
            waitingAcceptMid.isNotEmpty;
        if (waitingTransitionActive &&
            (leftMid == null ||
                leftMid.isEmpty ||
                leftMid == waitingPreviousMid)) {
          // Same guard as meetingEnded: ignore previous-call leave/reject while
          // waiting-call accept is transitioning, including ambiguous events
          // that omit a meeting id.
          return;
        }
        final action = e.meeting.meetingAction;
        if (_isLocalActorMeetingEvent(e.meeting)) {
          // This user left / declined: echo of this device's own action, or
          // the user declined on another of their devices.
          IsometrikLog.d(_tag, 'auto-handler — local leave/reject $leftMid');
          _markTerminated(leftMid);
          if (leftMid != null && _isRingingIncoming(leftMid)) {
            _logUnansweredIncoming(leftMid, IsometrikCallEndReason.declined);
            if (_hasCallWaitingSnapshot) {
              await _endRingingWaitingCall(
                leftMid,
                IsometrikNativeEndReason.declinedElsewhere,
              );
              return;
            }
            await endNativeCall(
              reason: IsometrikNativeEndReason.declinedElsewhere,
              meetingId: leftMid,
            );
            return;
          }
          await endNativeCall(
            reason: IsometrikNativeEndReason.remoteEnded,
            meetingId: leftMid,
          );
        } else if (action == IsometrikMeetingAction.joinRequestReject) {
          if (leftMid != null && _groupMeetingIds.contains(leftMid)) {
            // One invitee declined a group call; the others can still join.
            IsometrikLog.d(
              _tag,
              'auto-handler — group invitee declined $leftMid',
            );
            return;
          }
          IsometrikLog.d(_tag, 'auto-handler — callee declined $leftMid');
          // Leave so the meeting closes server-side; also marks it ended, so
          // the native echo sends nothing more.
          if (leftMid != null) {
            unawaited(leaveMeetingOnce(leftMid).catchError((Object _) {}));
          }
          await endNativeCall(
            reason: IsometrikNativeEndReason.remoteEnded,
            meetingId: leftMid,
          );
        } else {
          IsometrikLog.d(
            _tag,
            'auto-handler — remote member left, keep call active $leftMid',
          );
        }
      case IsometrikRoutedRemotePublishingStarted():
        IsometrikLog.d(
          _tag,
          'auto-handler — remote publishing, outgoing connected',
        );
        // iOS End&Accept: once media is flowing for the newly accepted call,
        // we can safely clear waiting-transition guards.
        final publishingMid = e.meeting.meetingId?.trim();
        final waitingAcceptMid = _waitingCallAcceptInProgressMeetingId?.trim();
        if (waitingAcceptMid != null &&
            waitingAcceptMid.isNotEmpty &&
            publishingMid == waitingAcceptMid) {
          _clearCallWaitingSnapshot();
          _waitingCallAcceptInProgressMeetingId = null;
          _waitingCallAcceptStartedAt = null;
        }
        await markOutgoingConnected();
      case IsometrikRoutedLocalSessionSuperseded():
        final mid =
            e.meeting.meetingId?.trim() ??
            meetingRouterContext.callDetailsMeetingId?.trim();
        if (_hasCallWaitingSnapshot &&
            mid != null &&
            mid == _callWaitingPreviousMeetingId?.trim()) {
          // A new call is ringing, so `callAnsweredByDeviceId` was reset, but
          // [mid] is the call already running on this device: its own
          // publishing event is not "answered elsewhere".
          IsometrikLog.d(_tag, 'auto-handler — own publishing on held $mid');
          return;
        }
        IsometrikLog.d(_tag, 'auto-handler — answered on another device $mid');
        _markTerminated(mid);
        if (mid != null && _isRingingIncoming(mid)) {
          _logUnansweredIncoming(mid, IsometrikCallEndReason.answeredElsewhere);
          if (_hasCallWaitingSnapshot) {
            await _endRingingWaitingCall(
              mid,
              IsometrikNativeEndReason.answeredElsewhere,
            );
            return;
          }
        }
        await endNativeCall(
          reason: IsometrikNativeEndReason.answeredElsewhere,
          meetingId: mid,
        );
      case IsometrikRoutedMeetingCreated():
        final meeting = e.meeting;
        final mid = meeting.meetingId?.trim();
        if (mid == null || mid.isEmpty) return;

        if (_deferIncomingRingToPushTrigger) {
          // PushKit/FCM is the primary trigger. Group calls are often delivered
          // on chat/call MQTT without a VoIP push — ring from MQTT when needed.
          if (_isIncomingCallShown && _incomingCallId == mid) {
            _pendingIncomingMeeting = _mergeIncomingPendingDetail(
              meeting,
              _pendingIncomingMeeting,
            );
            meetingRouterContext.callDetailsMeetingId = mid;
            return;
          }
          if (meeting.isGroupMeeting &&
              !isMeetingTerminated(mid) &&
              !_reportedIncomingMeetingIds.contains(mid)) {
            final createdBy =
                meeting.createdBy ??
                meeting.userId ??
                meeting.initiatorIdentifier ??
                meeting.senderId;
            if (createdBy == null ||
                createdBy != meetingRouterContext.currentUserId) {
              await reportIncomingCallFromMeeting(meeting);
            }
          }
          return;
        }

        // Non-Push mode: MQTT is the incoming-call trigger (no CallKit when
        // [usesNativeCallKit] is false). If UI is already shown, only refresh
        // pending details for the same call id.
        if (_isIncomingCallShown) {
          if (_incomingCallId == mid) {
            _pendingIncomingMeeting = _mergeIncomingPendingDetail(
              meeting,
              _pendingIncomingMeeting,
            );
            meetingRouterContext.callDetailsMeetingId = mid;
          }
          return;
        }

        final createdBy =
            meeting.createdBy ??
            meeting.userId ??
            meeting.initiatorIdentifier ??
            meeting.senderId;
        if (createdBy != null &&
            createdBy == meetingRouterContext.currentUserId) {
          return;
        }
        await reportIncomingCallFromMeeting(meeting);
      default:
        break;
    }
  }

  /// [mid] is ringing on this device and has not been answered.
  bool _isRingingIncoming(String mid) =>
      _isIncomingCallShown && _incomingCallId?.trim() == mid;

  /// Ends only the ringing waiting call [mid]; the call already in progress
  /// keeps going.
  Future<void> _endRingingWaitingCall(
    String mid,
    IsometrikNativeEndReason reason,
  ) async {
    _clearInAppIncoming();
    if (!_skipIosCallKit) {
      await native.endCurrentCall(callId: mid, reason: reason);
    }
    _restoreCallWaitingSnapshot(mid);
  }

  /// Drops the ringing waiting call [mid] and points the runtime state back
  /// at the call that was in progress before it rang.
  void _restoreCallWaitingSnapshot(String mid) {
    final previousMid = _callWaitingPreviousMeetingId?.trim();
    final previousUiMid = _callWaitingPreviousUiMeetingId?.trim();
    final previousAnsweredBy = _callWaitingPreviousAnsweredDeviceId;

    _isIncomingCallShown = false;
    _incomingCallId = null;
    _pendingIncomingMeeting = null;
    if (mid.isNotEmpty) _reportedIncomingMeetingIds.remove(mid);

    meetingRouterContext.nativeCallActive =
        previousMid != null && previousMid.isNotEmpty;
    meetingRouterContext.callDetailsMeetingId = previousMid;
    meetingRouterContext.uiMeetingId = previousUiMid;
    meetingRouterContext.callAnsweredByDeviceId = previousAnsweredBy;
    meetingRouterContext.outgoingCallPending = false;
    _clearCallWaitingSnapshot();
  }

  Future<void> _handleAutoNativeEvent(IsometrikNativeCallEvent e) async {
    if (_skipIosCallKit && _isIosCallKitLifecycleEvent(e.type)) {
      IsometrikLog.d(_tag, '${e.type} ignored (usePushKit=false)');
      return;
    }
    await _processCallEvent(e);
  }

  // ---------------------------------------------------------------------------
  // In-app incoming UI (iOS without CallKit)
  // ---------------------------------------------------------------------------

  void _presentInAppIncoming(IsometrikMeeting meeting, String mid) {
    final isGroup = _isGroupCall(primary: meeting);
    final initiator = _resolvePeerName(primary: meeting, fallback: '');
    final call = IsometrikIncomingCall(
      meetingId: mid,
      callerName: _resolveIncomingCallerName(meeting: meeting),
      callerImageUrl: _resolveIncomingImageUrl(primary: meeting),
      hasVideo: meeting.indicatesVideoCall,
      isGroupCall: isGroup,
      initiatorName: isGroup && initiator.isNotEmpty ? initiator : null,
    );
    inAppIncomingCall.value = call;
    if (_androidInAppIncoming) {
      // Native rings, times out and posts the notification (silently while
      // the app is in front: this also drops a heads-up already shown).
      unawaited(() async {
        await native.setInAppIncomingUi(enabled: true);
        _onShowIncomingCall?.call(call);
      }());
      return;
    }
    // CallKit's no-answer hangup is off in this mode; time out in Dart.
    _inAppIncomingTimeout?.cancel();
    final seconds =
        session.configuration?.callHangupTimeOnNoAnswerSeconds ?? 60;
    _inAppIncomingTimeout = Timer(
      Duration(milliseconds: (seconds * 1000).round()),
      () {
        if (inAppIncomingCall.value?.meetingId == mid) {
          unawaited(_endInAppIncoming(mid, timedOut: true));
        }
      },
    );
    final show = _onShowIncomingCall;
    if (show == null) {
      IsometrikLog.d(
        _tag,
        'incoming $mid has no UI — pass onShowIncomingCall '
        'to enableAutoCallHandling when usePushKit is false on iOS',
      );
      return;
    }
    // No CallKit ringtone in this mode — ring + vibrate natively. During call
    // waiting the active call owns the audio session, so vibrate only.
    _inAppRinging = true;
    unawaited(native.startIncomingRinger(inCall: _hasCallWaitingSnapshot));
    show(call);
  }

  void _clearInAppIncoming() {
    _inAppIncomingTimeout?.cancel();
    _inAppIncomingTimeout = null;
    _stopInAppRinger();
    if (inAppIncomingCall.value != null) inAppIncomingCall.value = null;
    if (defaultTargetPlatform == TargetPlatform.android && _androidInAppIncoming) {
      unawaited(native.setInAppIncomingUi(enabled: false));
    }
  }

  /// Silences the in-app incoming ringtone/vibration without declining —
  /// e.g. when the host could not present [IsometrikIncomingCallPage]. The
  /// call keeps ringing for the caller until the no-answer timeout.
  void silenceInAppIncomingRinger() => _stopInAppRinger();

  void _stopInAppRinger() {
    if (!_inAppRinging) return;
    _inAppRinging = false;
    unawaited(native.stopIncomingRinger());
  }

  /// Accept from the in-app incoming screen. Runs the same flow as a CallKit
  /// answer: accept API, then [onShowCallPage] with a connecting controller.
  Future<void> answerInAppIncomingCall(String meetingId) async {
    final call = inAppIncomingCall.value;
    if (call == null || call.meetingId != meetingId) return;
    // Android: answer before `setInAppIncomingUi(false)` — disabling in-app UI
    // must not restart the incoming FGS while we clear ringing.
    if (defaultTargetPlatform == TargetPlatform.android &&
        await native.answerIncomingCall(callId: meetingId)) {
      _clearInAppIncoming();
      return;
    }
    _clearInAppIncoming();
    await _processCallEvent(
      IsometrikNativeCallEvent(
        type: 'callAnswered',
        payload: <String, dynamic>{
          'callId': meetingId,
          'hasVideo': call.hasVideo,
          'callerName': call.callerName,
        },
      ),
    );
  }

  /// Decline from the in-app incoming screen. Runs the same flow as ending a
  /// ringing CallKit call: reject API + state reset.
  Future<void> declineInAppIncomingCall(String meetingId) =>
      _endInAppIncoming(meetingId, timedOut: false);

  Future<void> _endInAppIncoming(
    String meetingId, {
    required bool timedOut,
  }) async {
    final call = inAppIncomingCall.value;
    if (call == null || call.meetingId != meetingId) return;
    _clearInAppIncoming();
    if (_androidInAppIncoming) {
      // Native stops the ringing and sends `callEnded`; its handler rejects.
      await native.endCurrentCall(
        callId: meetingId,
        reason: timedOut
            ? IsometrikNativeEndReason.unanswered
            : IsometrikNativeEndReason.local,
      );
      return;
    }
    await _processCallEvent(
      IsometrikNativeCallEvent(
        type: 'callEnded',
        payload: <String, dynamic>{
          'callId': meetingId,
          'reason': timedOut ? 'unanswered' : 'local',
        },
      ),
    );
  }

  /// Native CallKit / ConnectionService events, also fed by the in-app
  /// incoming screen so both paths share one accept / decline implementation.
  Future<void> _processCallEvent(IsometrikNativeCallEvent e) async {
    if (e.type == 'incomingVoipPush') {
      final meeting = _meetingFromIncomingVoipNativeEvent(e);
      if (meeting == null) {
        return;
      }
      final rawPush = e.payload['payload'];
      // Verbose only; the logger masks the rtcToken.
      if (IsometrikLog.isEnabled(IsometrikLogLevel.verbose)) {
        IsometrikLog.v(_tag, 'VoIP push payload=${_jsonForLog(rawPush)}');
      }
      // Native PushKit already called `reportNewIncomingCall` when `nativeCallKitReported`
      // is true — never report again from Dart or the user sees two CallKit screens.
      var skipNativeCallKit = e.payload['nativeCallKitReported'] == true;
      if (!skipNativeCallKit && defaultTargetPlatform == TargetPlatform.iOS) {
        skipNativeCallKit = await native.wasCallKitReportedNatively();
      }
      final callkitError = (e.payload['callkitError'] as String?)?.trim();
      if (callkitError != null && callkitError.isNotEmpty) {
        skipNativeCallKit = false;
      }
      await reportIncomingCallFromMeeting(
        meeting,
        skipNativeCallKitReport: skipNativeCallKit,
      );
    } else if (e.type == 'providerReset') {
      await _cancelNativeHangupIfEnabled();
      // CallKit provider reset can happen without a usable call id payload.
      // Clear all runtime incoming ids to avoid stale dedupe/resource state.
      _resetRuntimeCallState(clearAllReportedIncomingIds: true);
    } else if (e.type == 'callAnswered') {
      // User accepted via CallKit — call accept API and show call page.
      // Answered from the notification: close the in-app incoming screen.
      _clearInAppIncoming();
      var pending = _pendingIncomingMeeting;
      if (pending == null) {
        final rawMeta = e.payload['metadata'];
        if (rawMeta is Map) {
          pending = IsometrikCallSdk.meetingFromVoipPayload(
            Map<String, dynamic>.from(rawMeta),
          );
        }
      }
      _pendingIncomingMeeting = null;

      // Freeze expected incoming call id so duplicate/stale events don't
      // misroute the accept API to the wrong meeting.
      final expectedIncomingId = _incomingCallId;
      // Incoming UI is no longer "ringing shown" once user has answered.
      // Keeping this true blocks future waiting-call incoming UI.
      _isIncomingCallShown = false;
      _incomingCallId = null;

      String? asString(dynamic v) {
        if (v == null) return null;
        if (v is String) return v;
        return v.toString();
      }

      // iOS native sends `callAnswered` payload as:
      //   { "callId": <activeCallId> }
      // so we must read `callId` (not `meetingId`).
      final meetingId =
          expectedIncomingId ??
          asString(e.payload['callId'])?.trim() ??
          pending?.meetingId?.trim() ??
          meetingRouterContext.callDetailsMeetingId?.trim();
      if (meetingId == null || meetingId.isEmpty) return;

      if (expectedIncomingId != null && meetingId != expectedIncomingId) {
        IsometrikLog.d(
          _tag,
          'ignoring stale callAnswered for mid=$meetingId '
          '(expected $expectedIncomingId)',
        );
        return;
      }

      // Idempotency: ignore duplicate accept actions for the same call.
      if (_lastIncomingCallAnsweredMeetingId != null &&
          _lastIncomingCallAnsweredMeetingId == meetingId) {
        return;
      }

      _lastIncomingCallAnsweredMeetingId = meetingId;
      _incomingAcceptInProgressMeetingId = meetingId;
      _incomingAcceptStartedAt = DateTime.now();
      if (_hasCallWaitingSnapshot) {
        _waitingCallAcceptInProgressMeetingId = meetingId;
        _waitingCallAcceptStartedAt = DateTime.now();
      }

      // Mark answered immediately to avoid `callEnded` arriving while the
      // REST accept API is still in-flight (race can otherwise trigger a
      // reject instead of leave).
      final deviceId = session.deviceId;
      if (deviceId != null) {
        meetingRouterContext.callAnsweredByDeviceId = deviceId;
      }
      await _cancelNativeHangupIfEnabled();

      final r = await acceptCall(meetingId: meetingId);
      switch (r) {
        case IsometrikSuccess(:final data):
          // Call waiting accept: end/leave previous call so new one becomes
          // the single active session.
          if (_hasCallWaitingSnapshot) {
            final previousMid = _callWaitingPreviousMeetingId?.trim();
            if (previousMid != null &&
                previousMid.isNotEmpty &&
                previousMid != meetingId) {
              try {
                await leaveMeetingOnce(previousMid);
              } catch (_) {}
            }
          }

          final resolvedMeetingId = data.meetingId?.trim() ?? meetingId;
          // Ensure router context points to the accepted waiting call.
          meetingRouterContext.callDetailsMeetingId = resolvedMeetingId;
          meetingRouterContext.nativeCallActive = true;
          meetingRouterContext.outgoingCallPending = false;
          final resolvedRtcToken = data.rtcToken ?? pending?.rtcToken;
          final nativeAnswHasVideo = e.payload['hasVideo'] == true;
          final resolvedCallType = _resolveCallType(
            primary: data,
            secondary: pending,
            nativeHasVideo: nativeAnswHasVideo,
          );
          final hasVideoForUi =
              resolvedCallType != IsometrikLiveCallType.audioCall;
          final isGroup = _isGroupCall(primary: data, secondary: pending);
          // Group: header shows the group name, as on the caller's screen.
          var peerName = isGroup
              ? (data.groupTitle ?? pending?.groupTitle ?? '')
              : _resolvePeerName(primary: data, secondary: pending);
          if (peerName.isEmpty || peerName == 'Unknown') {
            final fromNative = (e.payload['callerName'] as String?)?.trim();
            if (fromNative != null && fromNative.isNotEmpty) {
              peerName = fromNative;
            } else if (isGroup) {
              peerName = 'Group call';
            }
          }

          _incomingAcceptInProgressMeetingId = null;
          _incomingAcceptStartedAt = null;
          _incomingRingStartedAt.remove(meetingId);
          if (isGroup) _groupMeetingIds.add(resolvedMeetingId);

          final controller = IsometrikCallController(
            sdk: this,
            meetingId: resolvedMeetingId,
            peerName: peerName,
            isOutgoing: false,
            hasVideo: hasVideoForUi,
            rtcToken: resolvedRtcToken,
            peerImageUrl: _resolveIncomingImageUrl(
              primary: data,
              secondary: pending,
            ),
            isGroupCall: isGroup,
            members: _resolveMembers(primary: data, secondary: pending),
            initialStatus: IsometrikCallStatus.connecting,
            preflightPermissionsOnInit: _triggerPermissionsOnIncomingAccept,
          );
          _onShowCallPage?.call(controller);
          // Keep waiting-call transition markers until old-call `callEnded`
          // is consumed; otherwise a late ambiguous `callEnded` can tear down
          // the newly accepted call.
          _waitingCallAcceptInProgressMeetingId = resolvedMeetingId;
          _scheduleWaitingAcceptGuardCleanup(resolvedMeetingId);
        case IsometrikFailure(:final error):
          IsometrikLog.w(_tag, 'auto-handler — accept failed', error);
          _incomingAcceptInProgressMeetingId = null;
          _incomingAcceptStartedAt = null;
          _waitingCallAcceptInProgressMeetingId = null;
          _waitingCallAcceptStartedAt = null;
          _logUnansweredIncoming(
            meetingId,
            IsometrikCallEndReason.failed,
            meeting: pending,
          );
          // Tell the server, so the caller stops ringing. Also marks the
          // meeting ended, so the native echo sends nothing more.
          unawaited(rejectCallOnce(meetingId).catchError((Object _) {}));
          await endNativeCall(
            reason: IsometrikNativeEndReason.failed,
            meetingId: meetingId,
          );
      }
    } else if (e.type == 'incomingCallClosed') {
      // Android: another engine ended the call ringing here (the FCM isolate
      // got the caller's hang-up, or declined it). Drop it here too.
      final mid = e.payload['callId']?.toString().trim();
      final outcome = e.payload['outcome']?.toString();
      if (mid == null || mid.isEmpty || outcome == 'answered') return;
      if (!_isRingingIncoming(mid)) {
        if (_reportedIncomingMeetingIds.contains(mid) ||
            _incomingCallId == mid) {
          _resetRuntimeCallState(meetingId: mid);
        }
        return;
      }
      _logUnansweredIncoming(mid, switch (outcome) {
        'declined' || 'local' => IsometrikCallEndReason.declined,
        'answeredElsewhere' => IsometrikCallEndReason.answeredElsewhere,
        'failed' => IsometrikCallEndReason.failed,
        _ => IsometrikCallEndReason.missed,
      });
      _markTerminated(mid);
      _clearInAppIncoming();
      if (_hasCallWaitingSnapshot) {
        _restoreCallWaitingSnapshot(mid);
      } else {
        _resetRuntimeCallState(meetingId: mid);
      }
    } else if (e.type == 'callEnded') {
      // CallKit ended — if the call was never accepted, reject via API.
      String? asString(dynamic v) {
        if (v == null) return null;
        if (v is String) return v;
        return v.toString();
      }

      // iOS native sends `callEnded` as:
      //   { "callId": <activeCallId> }
      // Prefer context, but fall back to payload to avoid race conditions.
      final contextMeetingId = meetingRouterContext.callDetailsMeetingId
          ?.trim();
      final payloadMeetingId = asString(e.payload['callId'])?.trim();

      // iOS "End & Accept" race:
      // Old-call end can arrive with missing/ambiguous callId while context
      // already points to the new incoming call. In that case, never treat this
      // as the new incoming call ending; just end previous snapshot call.
      final waitingPreviousMid = _callWaitingPreviousMeetingId?.trim();
      final incomingMid = _incomingCallId?.trim();
      if (_hasCallWaitingSnapshot &&
          waitingPreviousMid != null &&
          waitingPreviousMid.isNotEmpty &&
          (payloadMeetingId == null || payloadMeetingId.isEmpty) &&
          incomingMid != null &&
          incomingMid.isNotEmpty &&
          contextMeetingId == incomingMid) {
        try {
          await leaveMeetingOnce(waitingPreviousMid);
        } catch (_) {}
        _clearCallWaitingSnapshot();
        _waitingCallAcceptInProgressMeetingId = null;
        _waitingCallAcceptStartedAt = null;
        return;
      }

      if (contextMeetingId != null &&
          payloadMeetingId != null &&
          payloadMeetingId != contextMeetingId) {
        IsometrikLog.d(
          _tag,
          'ignoring stale callEnded for mid=$payloadMeetingId '
          '(expected $contextMeetingId)',
        );
        return;
      }

      final normalizedMeetingId = contextMeetingId ?? payloadMeetingId;

      // Duplicate CallKit for one VoIP push: dismissing the extra UUID fires
      // `callEnded` while the user just answered — must not leave/reject the live call.
      final acceptMid = _incomingAcceptInProgressMeetingId?.trim();
      final acceptStarted = _incomingAcceptStartedAt;
      if (acceptMid != null &&
          acceptMid.isNotEmpty &&
          acceptStarted != null &&
          normalizedMeetingId != null &&
          normalizedMeetingId == acceptMid &&
          DateTime.now().difference(acceptStarted) <
              const Duration(seconds: 20)) {
        IsometrikLog.d(
          _tag,
          'ignore callEnded during CallKit accept '
          '(mid=$acceptMid, duplicate CallKit dismiss)',
        );
        return;
      }

      final waitingAcceptMid = _waitingCallAcceptInProgressMeetingId?.trim();
      final waitingTransitionActive =
          _hasCallWaitingSnapshot &&
          waitingAcceptMid != null &&
          waitingAcceptMid.isNotEmpty &&
          waitingPreviousMid != null &&
          waitingPreviousMid.isNotEmpty;
      final waitingAcceptAt = _waitingCallAcceptStartedAt;
      final waitingAcceptWindowActive =
          waitingAcceptAt != null &&
          DateTime.now().difference(waitingAcceptAt) <=
              const Duration(seconds: 12);
      if (waitingTransitionActive &&
          normalizedMeetingId == waitingPreviousMid) {
        // iOS End & Accept emits callEnded for previous call first. Do not
        // reset runtime state here, otherwise new accepted call setup is lost.
        try {
          await leaveMeetingOnce(waitingPreviousMid);
        } catch (_) {}
        // Keep transition guards until new call media starts (or timeout
        // fallback guards below), because iOS can emit another delayed old-call
        // `callEnded` with missing/ambiguous callId.
        return;
      }
      if (waitingTransitionActive &&
          waitingAcceptWindowActive &&
          normalizedMeetingId == waitingAcceptMid &&
          (payloadMeetingId == null ||
              payloadMeetingId.isEmpty ||
              payloadMeetingId == waitingAcceptMid ||
              payloadMeetingId == waitingPreviousMid)) {
        // During iOS End&Accept transition, old-call end may arrive without a
        // reliable callId while context already points to the newly accepted
        // meeting. Ignore this ambiguous event to avoid ending the new call.
        return;
      }
      final expectedIncomingMid = _incomingCallId?.trim();
      final isDeclinedWaitingCall =
          _hasCallWaitingSnapshot &&
          normalizedMeetingId != null &&
          expectedIncomingMid != null &&
          normalizedMeetingId == expectedIncomingMid;
      // Already left / rejected here, or ended by the server: this is the
      // native echo of that end, so no second leave / reject.
      final endedByServer =
          normalizedMeetingId != null &&
          normalizedMeetingId.isNotEmpty &&
          (_lastServerEndedMeetingId == normalizedMeetingId ||
              isMeetingTerminated(normalizedMeetingId));
      final nativeReason = asString(e.payload['reason'])?.trim();
      if (normalizedMeetingId != null && normalizedMeetingId.isNotEmpty) {
        // Idempotency: ignore duplicate end actions for the same call.
        final isDuplicateEnd =
            _lastIncomingCallEndedMeetingId == normalizedMeetingId;
        _lastIncomingCallEndedMeetingId = normalizedMeetingId;

        // Always reset SDK state (even on duplicates) so the next incoming call
        // can be processed cleanly. Only skip REST side-effects for dupes.
        if (!isDuplicateEnd && !endedByServer) {
          final wasAnswered =
              meetingRouterContext.callAnsweredByDeviceId != null;
          final wasOutgoing = meetingRouterContext.outgoingCallPending;
          if (wasAnswered || wasOutgoing) {
            try {
              await leaveMeetingOnce(normalizedMeetingId);
            } catch (_) {}
          } else {
            // Ringing incoming call ended on this device.
            _logUnansweredIncoming(normalizedMeetingId, switch (nativeReason) {
              'unanswered' => IsometrikCallEndReason.missed,
              'failed' => IsometrikCallEndReason.failed,
              _ => IsometrikCallEndReason.declined,
            });
            try {
              await rejectCallOnce(normalizedMeetingId);
            } catch (_) {}
          }
        }
      }
      if (isDeclinedWaitingCall) {
        // Keep the previous call going after declining the waiting call.
        _clearInAppIncoming();
        _restoreCallWaitingSnapshot(normalizedMeetingId);
        return;
      }
      _resetRuntimeCallState(
        meetingId: normalizedMeetingId,
        clearAllReportedIncomingIds:
            normalizedMeetingId == null || normalizedMeetingId.isEmpty,
      );
    }
  }

  IsometrikMeeting? _meetingFromIncomingVoipNativeEvent(
    IsometrikNativeCallEvent e,
  ) {
    final rawPayload = e.payload['payload'];
    IsometrikMeeting? meeting;
    if (rawPayload is Map) {
      meeting = IsometrikCallSdk.meetingFromVoipPayload(
        Map<String, dynamic>.from(rawPayload),
      );
    } else {
      IsometrikLog.d(
        _tag,
        'incomingVoipPush unexpected payload shape: '
        'rawPayloadType=${rawPayload.runtimeType}',
      );
      meeting = IsometrikCallSdk.meetingFromVoipPayload(
        Map<String, dynamic>.from(e.payload),
      );
    }
    if (meeting == null) return null;
    final nativeCaller = e.payload['callerName'] as String?;
    final nativeVideo = e.payload['hasVideo'] == true;
    return meeting
        .withVoipNativeCallerHint(nativeCaller)
        .withNativeHasVideoHint(nativeVideo);
  }

  bool _isLocalActorMeetingEvent(IsometrikMeeting meeting) =>
      isLocalMemberEvent(meeting, meetingRouterContext.currentUserId);

  // ---------------------------------------------------------------------------
  // Convenience: start outgoing call and get a ready-to-use controller
  // ---------------------------------------------------------------------------

  /// Create an outgoing call and return a ready-to-use [IsometrikCallController].
  ///
  /// The controller starts in [IsometrikCallStatus.calling] and transitions
  /// through ringing → connected as MQTT events arrive.
  ///
  /// Returns `null` if the call could not be created (already on a call,
  /// missing session, API failure). Show the result with [IsometrikCallPage]:
  /// ```dart
  /// final ctrl = await sdk.startCall(memberId: id, memberName: name);
  /// if (ctrl != null) IsometrikCallPage.show(context, controller: ctrl);
  /// ```
  ///
  /// [triggerPermissionsOnCallIntent] controls whether SDK preflights
  /// microphone/camera permissions immediately when controller is created.
  Future<IsometrikCallController?> startCall({
    required String memberId,
    required String memberName,
    String? memberImageUrl,
    IsometrikLiveCallType callType = IsometrikLiveCallType.audioCall,
    String? conversationId,
    bool triggerPermissionsOnCallIntent = true,
  }) async {
    final r = await createOutgoingCall(
      memberId: memberId,
      displayUser: IsometrikCallDisplayUser(
        userId: memberId,
        userName: memberName,
        avatarUrl: memberImageUrl,
      ),
      callType: callType,
      conversationId: conversationId,
    );
    switch (r) {
      case IsometrikSuccess(:final data):
        final mid = data.meetingId;
        if (mid == null) return null;
        return IsometrikCallController(
          sdk: this,
          meetingId: mid,
          peerName: memberName,
          isOutgoing: true,
          hasVideo: callType == IsometrikLiveCallType.videoCall,
          rtcToken: data.rtcToken,
          peerImageUrl: memberImageUrl,
          preflightPermissionsOnInit: triggerPermissionsOnCallIntent,
        );
      case IsometrikFailure(:final error):
        IsometrikLog.w(_tag, 'startCall failed', error);
        return null;
    }
  }

  /// Group version of [startCall]: creates a meeting with [memberIds] (the
  /// backend rings each of them) and returns a controller in
  /// [IsometrikCallStatus.calling]. One invitee declining does not end the
  /// call; it ends when everyone leaves or nobody answers.
  ///
  /// ```dart
  /// final ctrl = await sdk.startGroupCall(
  ///   memberIds: ids,
  ///   groupName: 'Design review',
  ///   callType: IsometrikLiveCallType.videoCall,
  /// );
  /// if (ctrl != null) IsometrikCallPage.show(context, controller: ctrl);
  /// ```
  Future<IsometrikCallController?> startGroupCall({
    required List<String> memberIds,
    required String groupName,
    String? groupImageUrl,
    IsometrikLiveCallType callType = IsometrikLiveCallType.audioCall,
    String? conversationId,
    bool triggerPermissionsOnCallIntent = true,
  }) async {
    final r = await createMeetingWithMembers(
      memberIds: memberIds,
      meetingDescription: groupName,
      callType: callType,
      conversationId: conversationId,
      meetingImageUrl: groupImageUrl,
    );
    switch (r) {
      case IsometrikSuccess(:final data):
        final mid = data.meetingId;
        if (mid == null) return null;
        final name = groupName.trim().isNotEmpty
            ? groupName.trim()
            : (data.groupTitle ?? 'Group call');
        return IsometrikCallController(
          sdk: this,
          meetingId: mid,
          peerName: name,
          isOutgoing: true,
          hasVideo: callType != IsometrikLiveCallType.audioCall,
          rtcToken: data.rtcToken,
          peerImageUrl: groupImageUrl ?? data.meetingImageUrl,
          isGroupCall: true,
          members: _resolveMembers(primary: data),
          // Created on v2: the creator is already publishing (as on web).
          publishingAlreadyStarted: isPublicMeeting(mid),
          preflightPermissionsOnInit: triggerPermissionsOnCallIntent,
        );
      case IsometrikFailure(:final error):
        IsometrikLog.w(_tag, 'startGroupCall failed', error);
        return null;
    }
  }

  /// Joins a meeting that is already running (e.g. from a meetings list or a
  /// "Join" button in a chat) and returns a controller in
  /// [IsometrikCallStatus.connecting].
  ///
  /// [displayName] / [imageUrl] override what the meeting payload provides.
  ///
  /// [publicMeeting]: join a v2 meeting (e.g. a web-created group or shared
  /// meeting link); see [joinMeeting].
  Future<IsometrikCallController?> joinCall({
    required String meetingId,
    String? displayName,
    String? imageUrl,
    bool publicMeeting = false,
    bool triggerPermissionsOnCallIntent = true,
  }) async {
    final r = await joinMeeting(
      meetingId: meetingId,
      publicMeeting: publicMeeting,
    );
    switch (r) {
      case IsometrikSuccess(:final data):
        final mid = data.meetingId ?? meetingId;
        final isGroup = data.isGroupMeeting;
        final name = (displayName?.trim().isNotEmpty ?? false)
            ? displayName!.trim()
            : isGroup
            ? (data.groupTitle ?? 'Group call')
            : _resolvePeerName(primary: data, fallback: 'Meeting');
        return IsometrikCallController(
          sdk: this,
          meetingId: mid,
          peerName: name,
          isOutgoing: false,
          hasVideo:
              _resolveCallType(primary: data) !=
              IsometrikLiveCallType.audioCall,
          rtcToken: data.rtcToken,
          peerImageUrl: imageUrl ?? _resolveIncomingImageUrl(primary: data),
          isGroupCall: isGroup,
          members: _resolveMembers(primary: data),
          initialStatus: IsometrikCallStatus.connecting,
          // The v2 join already called publish/start.
          publishingAlreadyStarted: isPublicMeeting(mid),
          preflightPermissionsOnInit: triggerPermissionsOnCallIntent,
        );
      case IsometrikFailure(:final error):
        IsometrikLog.w(_tag, 'joinCall failed', error);
        return null;
    }
  }

  /// Connects to a meeting your backend already created (it returned
  /// `meetingId` and `rtcToken`): no accept / reject handshake, the
  /// controller starts in [IsometrikCallStatus.connecting] and joins the
  /// media room at once. Same as the web SDK's `connectToMeeting`.
  ///
  /// Pass [publishingAlreadyStarted] when the backend already authorized
  /// publishing (or you called publish/start to get the token), so no second
  /// publish/start request is sent. Returns null without a `meetingId` or
  /// `rtcToken`.
  IsometrikCallController? connectCall(
    IsometrikMeeting meeting, {
    String? peerName,
    String? peerImageUrl,
    bool publishingAlreadyStarted = false,
    bool triggerPermissionsOnCallIntent = true,
  }) {
    final mid = meeting.meetingId?.trim() ?? '';
    final token = meeting.rtcToken?.trim() ?? '';
    if (mid.isEmpty || token.isEmpty) {
      IsometrikLog.w(_tag, 'connectCall needs meetingId and rtcToken');
      return null;
    }
    final isGroup = meeting.isGroupMeeting;
    if (isGroup) _groupMeetingIds.add(mid);
    _terminatedMeetings.remove(mid);
    meetingRouterContext.callDetailsMeetingId = mid;
    meetingRouterContext.callAnsweredByDeviceId = session.deviceId;
    final name = (peerName?.trim().isNotEmpty ?? false)
        ? peerName!.trim()
        : isGroup
        ? (meeting.groupTitle ?? 'Group call')
        : _resolvePeerName(primary: meeting, fallback: 'Meeting');
    return IsometrikCallController(
      sdk: this,
      meetingId: mid,
      peerName: name,
      isOutgoing: false,
      hasVideo:
          _resolveCallType(primary: meeting) != IsometrikLiveCallType.audioCall,
      rtcToken: token,
      peerImageUrl: peerImageUrl ?? _resolveIncomingImageUrl(primary: meeting),
      isGroupCall: isGroup,
      members: _resolveMembers(primary: meeting),
      initialStatus: IsometrikCallStatus.connecting,
      publishingAlreadyStarted: publishingAlreadyStarted,
      preflightPermissionsOnInit: triggerPermissionsOnCallIntent,
    );
  }

  Future<void> dispose() async {
    disableAutoCallHandling();
    await _nativeSub?.cancel();
    _meetingRouter?.dispose();
    _meetingRouter = null;
    await mqtt.dispose();
    _http?.close();
    await _callLogController.close();
    await _sessionExpiredController.close();
  }
}

class _EarlyCallEvent {
  _EarlyCallEvent(this.event, this.receivedAt);

  final IsometrikNativeCallEvent event;
  final DateTime receivedAt;
}

String _jsonForLog(Object? value) {
  try {
    return jsonEncode(value);
  } catch (_) {
    return value.toString();
  }
}
