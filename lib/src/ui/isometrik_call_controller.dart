import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:livekit_client/livekit_client.dart';
// Not exported from the barrel; same import the LiveKit example app uses.
// ignore: implementation_imports
import 'package:livekit_client/src/managers/broadcast_manager.dart';
import 'package:permission_handler/permission_handler.dart';

import '../api/isometrik_api_error.dart';
import '../livekit_session_manager.dart';
import '../models/models.dart';
import '../platform/isometrik_flutter_call_facade.dart';
import '../router/isometrik_meeting_router.dart';
import '../sdk/isometrik_call_sdk.dart';

/// Call lifecycle status — mirrors Swift `ISMCallStatus` in `ISMLiveCallView.swift`.
///
/// Transitions driven by MQTT events (see `MQTT+ISMCall.swift`):
///   outgoing: [calling] → [ringing] (callRinging) → [connected] (publishingStarted)
///   incoming: [connecting] (accepted) → [connected] (LiveKit + startPublishing)
enum IsometrikCallStatus {
  /// Outgoing: meeting created, waiting for remote device.
  calling,

  /// Remote device is ringing (MQTT `callRinging` message).
  ringing,

  /// Incoming accepted — setting up media (LiveKit connect + startPublishing).
  connecting,

  /// Call is live; timer running.
  connected,

  /// Call has ended.
  ended,
}

/// Manages the full state of an active call: status transitions, timer,
/// audio controls, video upgrade negotiation, and LiveKit media session.
///
/// Mirrors Swift `ISMLiveCallView` state + `MQTT+ISMCall.swift` event routing.
///
/// **Usage:** Create via [IsometrikCallSdk.startCall] for outgoing or from
/// the SDK's auto-handling for incoming. Pass to [IsometrikCallPage].
///
/// The controller listens to MQTT router events and native CallKit events
/// for its [meetingId] and updates status accordingly. It also manages
/// the LiveKit connection and REST `startPublishing` call when the call
/// becomes [IsometrikCallStatus.connected].
///
/// **Locked / background / terminated (iOS):** CallKit pre-warms audio; after LiveKit connects,
/// [handoffIosVoipCallAudioToLiveKit] stops native `setCategory` loops (audio glitch fix). Video keeps
/// a short pre-handoff watchdog only; audio never polls.
class IsometrikCallController extends ChangeNotifier {
  IsometrikCallController({
    required this.sdk,
    required this.meetingId,
    required this.peerName,
    required this.isOutgoing,
    this.hasVideo = false,
    this.rtcToken,
    this.peerImageUrl,
    this.preflightPermissionsOnInit = false,
    this.isGroupCall = false,
    this.members = const <IsometrikCallMember>[],
    IsometrikCallStatus initialStatus = IsometrikCallStatus.calling,
  }) : _status = initialStatus {
    _localVideoEnabled = hasVideo;
    // Audio → earpiece (phone-call style). Video → loudspeaker. User can toggle in-call.
    _speaker = hasVideo;
    _attach();
  }

  final IsometrikCallSdk sdk;
  final String meetingId;

  /// 1:1: the other person. Group: the group name.
  final String peerName;

  /// 1:1: the other person's photo. Group: the group photo.
  final String? peerImageUrl;
  final bool isOutgoing;

  /// Multi-party call. [peerName] / [peerImageUrl] then describe the group,
  /// never a participant tile.
  final bool isGroupCall;

  /// Meeting members from the create / join / incoming payload. The call page
  /// matches LiveKit participant identities against `memberId` /
  /// `memberIdentifier` for names and photos.
  final List<IsometrikCallMember> members;

  /// [members] plus everyone loaded by [fetchMeetingMembers] (e.g. people
  /// added mid-call), payload entries first.
  List<IsometrikCallMember> get allMembers {
    if (_meetingMembers.isEmpty) return members;
    final known = <String>{
      for (final m in members)
        if ((m.memberId ?? '').isNotEmpty) m.memberId!,
    };
    return <IsometrikCallMember>[
      ...members,
      for (final m in _meetingMembers)
        if (m.userId.isNotEmpty && !known.contains(m.userId))
          IsometrikCallMember(
            memberId: m.userId,
            memberName: m.userName,
            memberIdentifier: m.userIdentifier,
            memberProfileImageUrl: m.userProfileImageUrl,
            isPublishing: m.isPublishing,
            isAdmin: m.isAdmin,
          ),
    ];
  }

  final bool preflightPermissionsOnInit;
  bool get shouldBlurIncomingCallByDefault => !isOutgoing && sdk.blurIncomingUi;

  /// RTC token for LiveKit — set on creation (outgoing) or after accept API (incoming).
  String? rtcToken;

  /// Tracks whether video is active; toggled by video upgrade acceptance.
  bool hasVideo;

  /// True when in-call UI is shown as a minimized floating window.
  ///
  /// This lets host apps react consistently and avoids duplicating minimize
  /// state in multiple widgets.
  bool _isMinimized = false;
  bool get isMinimized => _isMinimized;

  /// Last on-screen position of minimized window (logical pixels).
  Offset _minimizedWindowOffset = const Offset(16, 120);
  Offset get minimizedWindowOffset => _minimizedWindowOffset;

  /// Last permission failure message shown in UI fallback.
  String? _permissionsMessage;
  String? get permissionsMessage => _permissionsMessage;
  bool _permissionPreflightTriggered = false;
  Future<bool>? _permissionRequestInFlight;

  /// True when required runtime permissions are missing for the active call mode.
  bool get hasMissingPermissions => _permissionsMessage != null;

  // ---------------------------------------------------------------------------
  // Status
  // ---------------------------------------------------------------------------

  IsometrikCallStatus _status;
  IsometrikCallStatus get status => _status;

  // ---------------------------------------------------------------------------
  // Timer
  // ---------------------------------------------------------------------------

  DateTime? _connectedAt;
  Timer? _tick;

  /// Formatted elapsed time since connected (e.g. "01:23" or "01:02:03").
  String get elapsed {
    final ca = _connectedAt;
    if (ca == null) return '';
    final d = DateTime.now().difference(ca);
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    if (h > 0) return '${h.toString().padLeft(2, '0')}:$m:$s';
    return '$m:$s';
  }

  /// Human-readable status label for the call UI.
  String get statusText => switch (_status) {
    IsometrikCallStatus.calling => 'Calling…',
    IsometrikCallStatus.ringing => 'Ringing…',
    IsometrikCallStatus.connecting => 'Connecting…',
    IsometrikCallStatus.connected => elapsed,
    IsometrikCallStatus.ended => 'Call Ended',
  };

  // ---------------------------------------------------------------------------
  // Audio controls
  // ---------------------------------------------------------------------------

  bool _muted = false;
  bool get isMuted => _muted;
  bool _muteToggleInProgress = false;

  /// While > 0, ignore native `muteUpdated` (app → CallKit sync, not user mute).
  int _nativeMuteSyncDepth = 0;

  bool _speaker = false;
  bool get isSpeaker => _speaker;
  bool _speakerToggleInProgress = false;

  // ---------------------------------------------------------------------------
  // Video controls
  // ---------------------------------------------------------------------------

  /// Whether the local camera stream is currently enabled.
  ///
  /// This is intentionally tracked in controller state so UI can react even
  /// when LiveKit publishes/unpublishes asynchronously.
  bool _localVideoEnabled = false;
  bool get isLocalVideoEnabled => _localVideoEnabled;

  /// Current preferred camera side for local publishing.
  bool _isFrontCamera = true;
  bool get isFrontCamera => _isFrontCamera;
  bool _cameraFlipInProgress = false;

  /// True when at least one local/remote video track is currently published.
  ///
  /// Used by UI to gracefully fall back to an audio-focused layout when all
  /// participants disable camera streams.
  bool get hasAnyVideoStreaming {
    final room = _liveKit.currentRoom;
    if (room == null) return false;

    bool hasTrack(Participant? participant) {
      if (participant == null) return false;
      for (final publication in participant.videoTrackPublications) {
        if (publication.track != null && !publication.muted) return true;
      }
      return false;
    }

    if (hasTrack(room.localParticipant)) return true;
    for (final participant in room.remoteParticipants.values) {
      if (hasTrack(participant)) return true;
    }
    return false;
  }

  // ---------------------------------------------------------------------------
  // Screen share
  // ---------------------------------------------------------------------------

  bool _screenShareBusy = false;

  /// True while a start/stop screen-share request is in flight.
  bool get isScreenShareBusy => _screenShareBusy;

  /// Android `mediaProjection` foreground service is running (API 34+ requirement).
  bool _androidCaptureServiceRunning = false;

  /// When each participant's screen share was first seen (ms since epoch).
  /// Only one presenter at a time: the newest share wins, and the local share
  /// stops automatically when someone else starts presenting.
  final Map<String, int> _screenShareStartedAt = <String, int>{};

  /// Shares published within this window count as simultaneous starts; the
  /// identity tie-break then decides who keeps presenting.
  static const int _shareRaceWindowMs = 1500;

  /// Screen share is available on Android (MediaProjection) and iOS
  /// (ReplayKit broadcast extension configured by the host app).
  bool get isScreenShareSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  /// True when this device is sharing its screen (track published, or the iOS
  /// system broadcast is running and LiveKit is about to publish).
  bool get isScreenSharing {
    final local = _liveKit.currentRoom?.localParticipant;
    if (local?.isScreenShareEnabled() ?? false) return true;
    return defaultTargetPlatform == TargetPlatform.iOS &&
        BroadcastManager().isBroadcasting;
  }

  /// The remote participant currently presenting, with its track. When more
  /// than one remote is sharing (e.g. during a takeover), the newest wins so
  /// every device shows the same presenter.
  ({RemoteParticipant participant, VideoTrack track})? get remoteScreenShare {
    final room = _liveKit.currentRoom;
    if (room == null) return null;
    ({RemoteParticipant participant, VideoTrack track})? best;
    var bestAt = -1;
    for (final participant in room.remoteParticipants.values) {
      final track = screenShareTrackOf(participant);
      if (track == null) continue;
      final at = _screenShareStartedAt[participant.identity] ?? 0;
      if (best == null || at > bestAt) {
        best = (participant: participant, track: track);
        bestAt = at;
      }
    }
    return best;
  }

  /// Screen-share video track of [participant] when published and unmuted.
  static VideoTrack? screenShareTrackOf(Participant? participant) {
    if (participant == null) return null;
    for (final publication in participant.videoTrackPublications) {
      if (!publication.isScreenShare || publication.muted) continue;
      final track = publication.track;
      if (track is VideoTrack) return track;
    }
    return null;
  }

  /// Live camera track of [participant], or `null` when the camera is off.
  ///
  /// Turning a camera off *mutes* its publication but keeps the track object,
  /// so muted publications must be skipped — rendering them shows a frozen
  /// last frame instead of the camera-off tile.
  static VideoTrack? cameraTrackOf(Participant? participant) {
    if (participant == null) return null;
    for (final publication in participant.videoTrackPublications) {
      // Screen share has its own layout. A muted camera stays published, so
      // skip it — otherwise the tile shows a frozen frame instead of the
      // camera-off avatar.
      if (publication.isScreenShare || publication.muted) continue;
      final track = publication.track;
      if (track is VideoTrack) return track;
    }
    return null;
  }

  static const ScreenShareCaptureOptions _screenShareCaptureOptions =
      IsometrikLiveKitSessionManager.screenShareCaptureOptions;

  // ---------------------------------------------------------------------------
  // Video upgrade (mirrors Swift ISMExpandableCallControlsViewDelegate)
  // ---------------------------------------------------------------------------

  IsometrikMeeting? _videoUpgradeRequest;
  IsometrikMeeting? get videoUpgradeRequest => _videoUpgradeRequest;

  bool _publishBusy = false;
  bool get isPublishBusy => _publishBusy;

  // ---------------------------------------------------------------------------
  // Audio routes (speaker / earpiece / AirPods / headset)
  // ---------------------------------------------------------------------------

  List<IsometrikAudioRoute> _audioRoutes = const <IsometrikAudioRoute>[];

  /// Outputs the call can switch to right now. Empty until the platform
  /// reports them.
  List<IsometrikAudioRoute> get audioRoutes => _audioRoutes;

  /// The output currently playing call audio, when known.
  IsometrikAudioRoute? get selectedAudioRoute {
    for (final r in _audioRoutes) {
      if (r.isSelected) return r;
    }
    return null;
  }

  /// AirPods / Bluetooth / wired / car is connected — the UI then shows a
  /// route picker instead of a plain speaker toggle.
  bool get hasExternalAudioDevice => _audioRoutes.any((r) => r.isExternal);

  /// Route the user picked from the menu; re-applied when LiveKit resets the
  /// speaker. Cleared by [toggleSpeaker] or when the device goes away.
  IsometrikAudioRoute? _userAudioRoute;
  bool _audioRouteSelectInProgress = false;
  StreamSubscription<List<MediaDevice>>? _hardwareDeviceSub;
  Timer? _audioRoutesRefreshTimer;

  // ---------------------------------------------------------------------------
  // Participants (meeting members API)
  // ---------------------------------------------------------------------------

  List<IsometrikMeetingMemberDetail> _meetingMembers =
      const <IsometrikMeetingMemberDetail>[];

  /// Everyone invited to this meeting, from `GET /meetings/v1/members`.
  /// Load with [fetchMeetingMembers].
  List<IsometrikMeetingMemberDetail> get meetingMembers => _meetingMembers;

  bool _membersLoading = false;
  bool get isLoadingMembers => _membersLoading;
  bool _membersLoadedOnce = false;
  bool _membersFetchInFlight = false;
  bool _membersRefetchQueued = false;
  Timer? _membersRefetchTimer;

  /// People were added to this call from the in-call "Add people" sheet.
  bool _addedParticipants = false;
  bool get hasAddedParticipants => _addedParticipants;

  /// More than two people: a group call, a 1:1 that had people added, or a
  /// room with several remotes.
  bool get isMultiParty =>
      isGroupCall ||
      _addedParticipants ||
      (_liveKit.currentRoom?.remoteParticipants.length ?? 0) > 1;

  /// Signed-in user id (to leave yourself out of participant lists).
  String? get localUserId => sdk.meetingRouterContext.currentUserId;

  // ---------------------------------------------------------------------------
  // LiveKit media session
  // ---------------------------------------------------------------------------

  final IsometrikLiveKitSessionManager _liveKit =
      IsometrikLiveKitSessionManager();
  IsometrikLiveKitSessionManager get liveKit => _liveKit;

  // ---------------------------------------------------------------------------
  // Subscriptions
  // ---------------------------------------------------------------------------

  StreamSubscription<IsometrikRoutedMeetingEvent>? _mqttSub;
  StreamSubscription<IsometrikNativeCallEvent>? _nativeSub;
  EventsListener<RoomEvent>? _roomListener;
  bool _endedCleanupStarted = false;
  bool _disposed = false;

  /// Native caller ringback is playing (outgoing call not yet picked up).
  bool _ringbackOn = false;

  /// Dedupes overlapping [refreshIosAudioAfterAppForegrounded] / `iosAppBecameActive` bursts.
  DateTime? _lastIosForegroundAudioRefresh;

  /// After handoff, native must not re-`setCategory` (LiveKit owns the session).
  bool _iosLiveKitAudioHandoffDone = false;

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  void _attach() {
    sdk.meetingRouterContext.uiMeetingId = meetingId;

    _mqttSub = sdk.meetingRouter.events.listen(_onMqttEvent);
    _nativeSub = sdk.native.events.listen(_onNativeEvent);
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      BroadcastManager().addListener(_onBroadcastStateChanged);
    }
    if (defaultTargetPlatform == TargetPlatform.android) {
      // AudioSwitch (flutter_webrtc) re-selects a device on connect / disconnect.
      _hardwareDeviceSub = Hardware.instance.onDeviceChange.stream.listen(
        (_) => _scheduleAudioRoutesRefresh(),
      );
    }
    unawaited(refreshAudioRoutes());
    _syncOutgoingRingback();

    // Optional SDK-level preflight so iOS system permission prompts can be
    // shown as soon as call intent starts (outgoing create / incoming accept).
    if (preflightPermissionsOnInit) {
      unawaited(preflightPermissionsIfNeeded());
    }

    // Incoming-accepted: immediately start connecting media.
    if (_status == IsometrikCallStatus.connecting) {
      _connectAndPublish();
    }

    // iOS / incoming: CallKit may activate AVAudioSession before our EventChannel
    // listener is attached (PushKit terminated wake). Mirrors `callAudioSessionActivated`.
    // Outgoing uses the same event once media connects; skip avoid redundant polling.
    if (defaultTargetPlatform == TargetPlatform.iOS && !isOutgoing) {
      unawaited(_iosAudioRecoveryWhenCallKitSessionReady());
    }
  }

  void _onMqttEvent(IsometrikRoutedMeetingEvent e) {
    final mid = e.meeting.meetingId;
    if (mid == null || mid != meetingId) return;

    switch (e) {
      case IsometrikRoutedCallRinging():
        _setStatus(IsometrikCallStatus.ringing);
      case IsometrikRoutedRemotePublishingStarted():
        // Remote user published — our turn to connect & publish.
        _connectAndPublish();
      case IsometrikRoutedMeetingEnded():
        debugPrint('IsometrikCallController[$meetingId]: meeting ended');
        _setStatus(IsometrikCallStatus.ended);
      case IsometrikRoutedMemberLeftOrRejected():
        // Group-call safe behavior:
        // - joinRequestReject means this local session cannot continue.
        // - memberLeft should not end everyone; only end when this client left.
        final action = e.meeting.meetingAction;
        if (action == IsometrikMeetingAction.joinRequestReject ||
            _isLocalMemberLeftEvent(e.meeting)) {
          debugPrint(
            'IsometrikCallController[$meetingId]: local leave/reject -> end call',
          );
          _setStatus(IsometrikCallStatus.ended);
        } else {
          debugPrint(
            'IsometrikCallController[$meetingId]: remote participant left, keeping call active',
          );
          _scheduleMembersRefetch();
          notifyListeners();
        }
      case IsometrikRoutedVideoUpgradeRequest():
        _videoUpgradeRequest = e.meeting;
        notifyListeners();
      case IsometrikRoutedVideoUpgradeRejected():
        _videoUpgradeRequest = null;
        notifyListeners();
      case IsometrikRoutedVideoUpgradeAccepted():
        _videoUpgradeRequest = null;
        hasVideo = true;
        _localVideoEnabled = true;
        unawaited(_syncLocalMediaState());
        notifyListeners();
      default:
        break;
    }
  }

  bool _isLocalMemberLeftEvent(IsometrikMeeting meeting) {
    final localUserId = sdk.meetingRouterContext.currentUserId;
    if (localUserId == null || localUserId.isEmpty) return false;
    final actor =
        meeting.userId ??
        meeting.senderId ??
        meeting.createdBy ??
        meeting.initiatorIdentifier;
    return actor != null && actor == localUserId;
  }

  void _onNativeEvent(IsometrikNativeCallEvent e) {
    if (e.type == 'callEnded') {
      _setStatus(IsometrikCallStatus.ended);
      return;
    }
    // iOS CallKit: session activates before LiveKit may have connected (cold wake). Poll until the
    // room exists, then run the same recovery as post-connect (synthetic interruption + LiveKit route).
    if (e.type == 'callAudioSessionActivated') {
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        unawaited(_iosAudioRecoveryWhenCallKitSessionReady());
      } else if (_liveKit.currentRoom != null) {
        unawaited(_syncLocalAudioState());
      }
      return;
    }
    // iOS: every unlock / resume — works when [IsometrikCallPage] has no lifecycle
    // (minimized PiP) or events race PushKit cold-start (terminated → answer).
    if (e.type == 'iosAppBecameActive') {
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        unawaited(refreshIosAudioAfterAppForegrounded());
        // Lock screen: mic permission prompt often cannot complete until unlock — retry connect.
        if (_status == IsometrikCallStatus.connecting &&
            hasMissingPermissions) {
          unawaited(retryPermissionFlow());
        }
      }
      return;
    }
    if (e.type == 'muteUpdated') {
      if (_nativeMuteSyncDepth > 0) return;
      final dynamic rawMuted = e.payload['isMuted'];
      if (rawMuted is! bool) return;
      final eventCallId = (e.payload['callId'] as String?)?.trim();
      // When native includes a scoped id (almost always does), reject cross-talk.
      if (eventCallId != null &&
          eventCallId.isNotEmpty &&
          eventCallId != meetingId) {
        return;
      }
      if (_muteToggleInProgress) return;
      if (_muted == rawMuted) return;
      _muted = rawMuted;
      notifyListeners();
      final local = _liveKit.currentRoom?.localParticipant;
      if (local != null) {
        unawaited(() async {
          try {
            await local.setMicrophoneEnabled(!_muted);
          } catch (err) {
            debugPrint('IsometrikCallController: native mute sync error: $err');
          }
        }());
      }
      return;
    }
    if (e.type == 'audioRoutesChanged') {
      final eventCallId = (e.payload['callId'] as String?)?.trim();
      if (eventCallId != null &&
          eventCallId.isNotEmpty &&
          eventCallId != meetingId) {
        return;
      }
      if (_audioRouteSelectInProgress) return;
      _setAudioRoutes(IsometrikAudioRoute.listFrom(e.payload['routes']));
      return;
    }
    // Android forwards this after setSpeaker; iOS emits when route changes from native.
    if (e.type == 'speakerUpdated') {
      final dynamic raw = e.payload['isSpeakerOn'];
      if (raw is! bool) return;
      final eventCallId = (e.payload['callId'] as String?)?.trim();
      if (eventCallId != null &&
          eventCallId.isNotEmpty &&
          eventCallId != meetingId) {
        return;
      }
      if (_speakerToggleInProgress || _audioRouteSelectInProgress) return;
      if (_speaker == raw) return;
      _speaker = raw;
      notifyListeners();
      final room = _liveKit.currentRoom;
      if (room != null) {
        unawaited(() async {
          try {
            await room.setSpeakerOn(_speaker);
          } catch (err) {
            debugPrint(
              'IsometrikCallController: speakerUpdated → LiveKit error: $err',
            );
          }
        }());
      }
    }
  }

  void _setStatus(IsometrikCallStatus s) {
    if (_status == s || _status == IsometrikCallStatus.ended) return;
    _status = s;
    _syncOutgoingRingback();
    if (s == IsometrikCallStatus.ended) {
      unawaited(_cleanupAfterEnded());
    }
    notifyListeners();
  }

  /// Caller hears a ringback tone while the outgoing call is calling /
  /// ringing. Stops on connected (before LiveKit takes the audio session) and
  /// on ended (declined, cancelled, no-answer timeout, remote end).
  void _syncOutgoingRingback() {
    final shouldRing =
        isOutgoing &&
        !_disposed &&
        (_status == IsometrikCallStatus.calling ||
            _status == IsometrikCallStatus.ringing);
    if (shouldRing == _ringbackOn) return;
    _ringbackOn = shouldRing;
    if (shouldRing) {
      unawaited(sdk.native.startOutgoingRingback(hasVideo: hasVideo));
    } else {
      unawaited(sdk.native.stopOutgoingRingback());
    }
  }

  Future<void> _cleanupAfterEnded() async {
    if (_endedCleanupStarted) return;
    _endedCleanupStarted = true;
    _iosLiveKitAudioHandoffDone = false;
    _isMinimized = false;
    _tick?.cancel();
    try {
      await _disconnectMedia();
    } catch (_) {}
    // Idempotent on native side; safe for remote-ended and local-ended paths.
    try {
      await sdk.endNativeCall();
    } catch (_) {}
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      try {
        await sdk.native.endIosVoipCallAudio();
      } catch (_) {}
    }
  }

  /// Connect LiveKit room, call `startPublishing` API, start timer.
  /// Called when: (a) outgoing call — remote publishingStarted,
  ///              (b) incoming call — after accept API succeeds.
  Future<void> _connectAndPublish() async {
    if (_status == IsometrikCallStatus.connected) return;

    final granted = await _ensureRequiredPermissions();
    if (!granted) {
      if (defaultTargetPlatform == TargetPlatform.iOS && !isOutgoing) {
        unawaited(_iosRetryConnectWhenUnlockedOrPermissionsGranted());
      }
      return;
    }

    _connectedAt = DateTime.now();
    _setStatus(IsometrikCallStatus.connected);

    _tick?.cancel();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      notifyListeners();
    });

    // Cancel the no-answer hangup timer (mirrors Swift startTheCall).
    if (sdk.invokesNativeCallBridge) {
      try {
        await sdk.native.cancelScheduledHangup();
      } catch (_) {}
    }

    final token = rtcToken;
    final url = sdk.configuration?.streamingUrl;
    if (token != null && token.isNotEmpty && url != null) {
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        // Native watchdog keeps AVAudioSession alive when Dart timers stall (background / locked).
        await sdk.native.beginIosVoipCallAudio(
          hasVideo: hasVideo,
          preferSpeaker: _speaker,
        );
      }
      try {
        final room = await _liveKit.connect(
          url: url,
          token: token,
          fastPublishCamera: hasVideo,
        );
        _bindRoomListener(room);
        // CallKit can mark the call muted before tracks exist — default mic on for UX.
        _muted = false;
        notifyListeners();
        await _syncLocalMediaState();
        await _syncLocalAudioState(syncNativeMute: true);
        unawaited(refreshAudioRoutes());
        if (isGroupCall) unawaited(fetchMeetingMembers());
        if (defaultTargetPlatform == TargetPlatform.iOS) {
          // Video: one hard reset before handoff. Audio: no interruption cycle (causes glitch loop).
          await _iosRefreshNativeVoipAudio(hardReset: hasVideo);
        }
      } catch (e) {
        debugPrint('IsometrikCallController: LiveKit connect error: $e');
      }
    }

    try {
      await sdk.startPublishing(meetingId: meetingId);
    } catch (e) {
      debugPrint('IsometrikCallController: startPublishing error: $e');
    }

    if (defaultTargetPlatform == TargetPlatform.iOS &&
        token != null &&
        token.isNotEmpty &&
        url != null) {
      await _iosHandoffAudioToLiveKit();
    }
  }

  /// Lock screen: first permission attempt can fail before unlock — poll briefly and run connect.
  Future<void> _iosRetryConnectWhenUnlockedOrPermissionsGranted() async {
    for (var i = 0; i < 24; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (_status == IsometrikCallStatus.ended) return;
      if (_status == IsometrikCallStatus.connected &&
          _liveKit.currentRoom != null) {
        return;
      }
      final granted = await _ensureRequiredPermissions();
      if (granted &&
          (_status == IsometrikCallStatus.connecting ||
              _status == IsometrikCallStatus.ringing)) {
        await _connectAndPublish();
        return;
      }
    }
  }

  /// iOS: native coordinator before LiveKit handoff; LiveKit-only route tweaks after handoff.
  Future<void> _iosRefreshNativeVoipAudio({required bool hardReset}) async {
    try {
      if (!_iosLiveKitAudioHandoffDone) {
        await sdk.native.refreshIosVoipCallAudio(
          hasVideo: hasVideo,
          preferSpeaker: _speaker,
          hardReset: hardReset,
        );
      }
      final room = _liveKit.currentRoom;
      if (room != null) {
        await room.setSpeakerOn(_speaker);
        if (!_muted) {
          await room.localParticipant?.setMicrophoneEnabled(true);
        }
      }
      if (hardReset && !_iosLiveKitAudioHandoffDone) {
        await _syncLocalAudioState(syncNativeMute: false);
      }
    } catch (e) {
      debugPrint('IsometrikCallController: _iosRefreshNativeVoipAudio: $e');
    }
  }

  Future<void> _iosHandoffAudioToLiveKit() async {
    if (_iosLiveKitAudioHandoffDone) return;
    try {
      await sdk.native.handoffIosVoipCallAudioToLiveKit();
      _iosLiveKitAudioHandoffDone = true;
    } catch (e) {
      debugPrint('IsometrikCallController: _iosHandoffAudioToLiveKit: $e');
    }
  }

  /// CallKit `didActivate` can arrive before `Room.connect` — poll briefly, then one native refresh.
  Future<void> _iosAudioRecoveryWhenCallKitSessionReady() async {
    if (_status == IsometrikCallStatus.ended) return;
    if (_iosLiveKitAudioHandoffDone) return;
    if (_liveKit.currentRoom != null) {
      await _iosRefreshNativeVoipAudio(hardReset: false);
      return;
    }
    for (var i = 0; i < 32; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 265));
      if (_status == IsometrikCallStatus.ended) return;
      if (_iosLiveKitAudioHandoffDone) return;
      if (_liveKit.currentRoom != null) {
        await _iosRefreshNativeVoipAudio(hardReset: false);
        return;
      }
    }
  }

  /// iOS: when the user returns to the app after answering from CallKit / notification, WebRTC audio
  /// often needs a refresh (LiveKit Flutter + background). Safe no-op if not connected.
  ///
  /// **Reuse:** Also invoked from native `iosAppBecameActive` + minimized PiP
  /// [WidgetsBindingObserver], with debouncing to absorb duplicate signals.
  Future<void> refreshIosAudioAfterAppForegrounded() async {
    if (defaultTargetPlatform != TargetPlatform.iOS) return;
    if (_status != IsometrikCallStatus.connected) return;
    if (_liveKit.currentRoom == null) return;
    // LiveKit owns the session — only adjust speaker/mic via LiveKit APIs.
    if (_iosLiveKitAudioHandoffDone) {
      final room = _liveKit.currentRoom;
      if (room != null) {
        try {
          await room.setSpeakerOn(_speaker);
          if (!_muted) {
            await room.localParticipant?.setMicrophoneEnabled(true);
          }
        } catch (e) {
          debugPrint(
            'IsometrikCallController: refreshIosAudioAfterAppForegrounded: $e',
          );
        }
      }
      return;
    }

    final now = DateTime.now();
    final last = _lastIosForegroundAudioRefresh;
    const debounce = Duration(milliseconds: 650);
    if (last != null && now.difference(last) < debounce) {
      return;
    }
    _lastIosForegroundAudioRefresh = now;

    await _iosRefreshNativeVoipAudio(hardReset: false);
  }

  /// Requests and validates permissions needed for the current call mode.
  ///
  /// Audio call requires microphone; video call requires both microphone + camera.
  /// Returns `true` only when all required permissions are granted.
  Future<bool> _ensureRequiredPermissions() async {
    final inFlight = _permissionRequestInFlight;
    if (inFlight != null) {
      return inFlight;
    }
    final request = _requestRequiredPermissionsInternal();
    _permissionRequestInFlight = request;
    try {
      return await request;
    } finally {
      if (identical(_permissionRequestInFlight, request)) {
        _permissionRequestInFlight = null;
      }
    }
  }

  Future<bool> _requestRequiredPermissionsInternal() async {
    final required = <Permission>[
      Permission.microphone,
      if (hasVideo) Permission.camera,
    ];

    Map<Permission, PermissionStatus> statuses;
    try {
      statuses = await required.request();
    } on PlatformException catch (e) {
      // iOS permission_handler rejects concurrent requests with this error.
      // Wait briefly and read current permission state instead of failing call setup.
      if (e.code == 'ERROR_ALREADY_REQUESTING_PERMISSIONS') {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        statuses = <Permission, PermissionStatus>{
          for (final permission in required)
            permission: await permission.status,
        };
      } else {
        rethrow;
      }
    }
    final missing = <String>[];
    var needsSettings = false;

    for (final entry in statuses.entries) {
      final permission = entry.key;
      final status = entry.value;
      if (status.isGranted) continue;

      if (permission == Permission.microphone) {
        missing.add('Microphone');
      } else if (permission == Permission.camera) {
        missing.add('Camera');
      } else {
        missing.add(permission.toString());
      }

      if (status.isPermanentlyDenied || status.isRestricted) {
        needsSettings = true;
      }
    }

    if (missing.isEmpty) {
      _permissionsMessage = null;
      notifyListeners();
      return true;
    }

    final missingText = missing.join(' and ');
    _permissionsMessage = needsSettings
        ? '$missingText permission is required. Please enable it from Settings.'
        : '$missingText permission is required to continue this call.';
    notifyListeners();
    return false;
  }

  /// Public permission preflight used by the call page.
  ///
  /// This prompts as soon as the in-call UI is shown, instead of waiting for
  /// later call lifecycle events.
  Future<bool> ensurePermissionsForCurrentCall() {
    return preflightPermissionsIfNeeded();
  }

  /// Triggers one-time permission preflight for this controller lifecycle.
  ///
  /// Safe to call from multiple places (SDK, call page, retry buttons).
  Future<bool> preflightPermissionsIfNeeded() async {
    if (_permissionPreflightTriggered) {
      return !hasMissingPermissions;
    }
    _permissionPreflightTriggered = true;
    return _ensureRequiredPermissions();
  }

  /// Public retry hook for the fallback UI after user grants permissions.
  Future<void> retryPermissionFlow() async {
    final granted = await _ensureRequiredPermissions();
    if (granted && _status != IsometrikCallStatus.ended) {
      await _connectAndPublish();
    }
  }

  /// Opens app settings so user can manually grant blocked permissions.
  Future<bool> openPermissionSettings() {
    return openAppSettings();
  }

  // ---------------------------------------------------------------------------
  // User actions
  // ---------------------------------------------------------------------------

  /// Toggle microphone mute.
  Future<void> toggleMute() async {
    if (_muteToggleInProgress) return;
    _muteToggleInProgress = true;
    _muted = !_muted;
    notifyListeners();
    try {
      final local = _liveKit.currentRoom?.localParticipant;
      if (local != null) {
        try {
          await local.setMicrophoneEnabled(!_muted);
        } catch (e) {
          debugPrint('IsometrikCallController: toggleMute error: $e');
        }
      }
      // Always mirror mute to CallKit / ConnectionService — previously we only updated
      // native when LiveKit had not connected yet, so the lock screen mute UI lied.
      await _syncNativeCallUiIndicators();
    } finally {
      _muteToggleInProgress = false;
      notifyListeners();
    }
  }

  Future<void> _applySpeakerRoute() async {
    // A route picked from the menu (e.g. earpiece while AirPods are
    // connected) wins over the plain speaker flag while it still exists.
    final userRoute = _userAudioRoute;
    if (userRoute != null) {
      if (_audioRoutes.any((r) => r.id == userRoute.id)) {
        await _applyAudioRoute(userRoute);
        return;
      }
      _userAudioRoute = null;
    }
    // iOS AVAudioSession override first so LiveKit/WebRTC does not fight a `.defaultToSpeaker` session.
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      try {
        await sdk.native.setSpeaker(_speaker);
      } catch (_) {}
    }
    final room = _liveKit.currentRoom;
    if (room != null) {
      try {
        await room.setSpeakerOn(_speaker);
      } catch (e) {
        debugPrint('IsometrikCallController: applySpeakerRoute error: $e');
      }
    }
  }

  /// Toggle speaker / earpiece.
  Future<void> toggleSpeaker() async {
    if (_speakerToggleInProgress) return;
    _speakerToggleInProgress = true;
    _userAudioRoute = null;
    _speaker = !_speaker;
    notifyListeners();
    try {
      await _applySpeakerRoute();
    } finally {
      _speakerToggleInProgress = false;
      notifyListeners();
      _scheduleAudioRoutesRefresh();
    }
  }

  /// Reloads [audioRoutes] from the platform.
  Future<void> refreshAudioRoutes() async {
    if (_disposed) return;
    try {
      final routes = await sdk.native.getAudioRoutes();
      if (_disposed || _audioRouteSelectInProgress) return;
      _setAudioRoutes(routes);
    } catch (e) {
      debugPrint('IsometrikCallController: getAudioRoutes error: $e');
    }
  }

  void _scheduleAudioRoutesRefresh() {
    _audioRoutesRefreshTimer?.cancel();
    _audioRoutesRefreshTimer = Timer(
      const Duration(milliseconds: 500),
      () => unawaited(refreshAudioRoutes()),
    );
  }

  void _setAudioRoutes(List<IsometrikAudioRoute> routes) {
    if (listEquals(routes, _audioRoutes)) return;
    _audioRoutes = routes;
    final userRoute = _userAudioRoute;
    if (userRoute != null && !routes.any((r) => r.id == userRoute.id)) {
      _userAudioRoute = null;
    }
    // Keep the speaker flag in step with what is really playing (e.g. AirPods
    // connected mid-call take over from the loudspeaker). Only once media is
    // up — before that the OS reports its default route, not the call's.
    final selected = selectedAudioRoute;
    if (selected != null &&
        !_speakerToggleInProgress &&
        _liveKit.currentRoom != null) {
      _speaker = selected.type == IsometrikAudioRouteType.speaker;
    }
    _safeNotify();
  }

  /// Sends call audio to [route] (from [audioRoutes]).
  Future<void> selectAudioRoute(IsometrikAudioRoute route) async {
    if (_audioRouteSelectInProgress) return;
    _audioRouteSelectInProgress = true;
    _userAudioRoute = route;
    _speaker = route.type == IsometrikAudioRouteType.speaker;
    // Show the tick on the new route straight away.
    _audioRoutes = <IsometrikAudioRoute>[
      for (final r in _audioRoutes)
        IsometrikAudioRoute(
          id: r.id,
          name: r.name,
          type: r.type,
          isSelected: r.id == route.id,
        ),
    ];
    notifyListeners();
    try {
      await _applyAudioRoute(route);
    } finally {
      _audioRouteSelectInProgress = false;
      _safeNotify();
      _scheduleAudioRoutesRefresh();
    }
  }

  Future<void> _applyAudioRoute(IsometrikAudioRoute route) async {
    final toSpeaker = route.type == IsometrikAudioRouteType.speaker;
    final room = _liveKit.currentRoom;
    if (defaultTargetPlatform == TargetPlatform.android) {
      // flutter_webrtc's AudioSwitch owns Android routing; ids match its kinds.
      try {
        final outputs = await Hardware.instance.audioOutputs();
        MediaDevice? device;
        for (final d in outputs) {
          if (d.deviceId == route.id) device = d;
        }
        if (device != null) {
          await Hardware.instance.selectAudioOutput(device);
        } else if (room != null) {
          await room.setSpeakerOn(toSpeaker);
        }
      } catch (e) {
        debugPrint('IsometrikCallController: selectAudioOutput error: $e');
      }
      return;
    }
    // iOS: let LiveKit set its speaker flag first, then pin the exact port
    // natively so the preferred input (AirPods / earpiece) sticks.
    if (room != null) {
      try {
        await room.setSpeakerOn(toSpeaker);
      } catch (e) {
        debugPrint('IsometrikCallController: setSpeakerOn error: $e');
      }
    }
    try {
      await sdk.native.setAudioRoute(route);
    } catch (e) {
      debugPrint('IsometrikCallController: setAudioRoute error: $e');
    }
  }

  // ---------------------------------------------------------------------------
  // Participants
  // ---------------------------------------------------------------------------

  /// Loads [meetingMembers] from the API. Overlapping calls are coalesced.
  Future<void> fetchMeetingMembers() async {
    if (_disposed) return;
    if (_membersFetchInFlight) {
      _membersRefetchQueued = true;
      return;
    }
    _membersFetchInFlight = true;
    _membersLoading = !_membersLoadedOnce;
    _safeNotify();
    try {
      final r = await sdk.fetchMeetingMembers(meetingId: meetingId);
      if (_disposed) return;
      switch (r) {
        case IsometrikSuccess(:final data):
          _meetingMembers = data.members;
          _membersLoadedOnce = true;
        case IsometrikFailure(:final error):
          debugPrint('IsometrikCallController: fetch members error: $error');
      }
    } catch (e) {
      debugPrint('IsometrikCallController: fetch members error: $e');
    } finally {
      _membersFetchInFlight = false;
      _membersLoading = false;
      _safeNotify();
    }
    if (_membersRefetchQueued) {
      _membersRefetchQueued = false;
      await fetchMeetingMembers();
    }
  }

  /// Refetch after joins / leaves — only once the list has been used.
  void _scheduleMembersRefetch() {
    if (!_membersLoadedOnce && !isMultiParty) return;
    _membersRefetchTimer?.cancel();
    _membersRefetchTimer = Timer(
      const Duration(milliseconds: 800),
      () => unawaited(fetchMeetingMembers()),
    );
  }

  /// Users who can be added to this call. Use [searchTag] to filter.
  Future<IsometrikResult<List<IsometrikEligibleMember>>> fetchEligibleMembers({
    String? searchTag,
    int skip = 0,
    int limit = 20,
  }) => sdk.fetchEligibleMeetingMembers(
    meetingId: meetingId,
    searchTag: searchTag,
    skip: skip,
    limit: limit,
  );

  /// Adds [people] to this call; the backend rings them. They show as
  /// "not connected" until they join.
  Future<IsometrikResult<Null>> addMembers(
    List<IsometrikEligibleMember> people,
  ) async {
    if (people.isEmpty) return const IsometrikSuccess<Null>(null);
    final r = await sdk.addMeetingMembers(
      meetingId: meetingId,
      memberIds: <String>[for (final p in people) p.userId],
    );
    if (_disposed) return r;
    if (r is IsometrikSuccess<Null>) {
      _addedParticipants = true;
      final known = <String>{for (final m in _meetingMembers) m.userId};
      _meetingMembers = <IsometrikMeetingMemberDetail>[
        ..._meetingMembers,
        for (final p in people)
          if (!known.contains(p.userId))
            IsometrikMeetingMemberDetail(
              userId: p.userId,
              userName: p.userName,
              userIdentifier: p.userIdentifier,
              userProfileImageUrl: p.userProfileImageUrl,
              online: p.online,
            ),
      ];
      notifyListeners();
      unawaited(fetchMeetingMembers());
    }
    return r;
  }

  /// Enable/disable local camera stream without ending the call.
  Future<void> toggleLocalVideo() async {
    if (!hasVideo || _status == IsometrikCallStatus.ended) return;

    final target = !_localVideoEnabled;
    if (target) {
      final granted = await _ensureRequiredPermissionsForVideoUpgrade();
      if (!granted) return;
    }

    _localVideoEnabled = target;
    notifyListeners();

    final local = _liveKit.currentRoom?.localParticipant;
    if (local == null) return;
    try {
      await local.setCameraEnabled(
        target,
        cameraCaptureOptions: CameraCaptureOptions(
          cameraPosition: _isFrontCamera
              ? CameraPosition.front
              : CameraPosition.back,
        ),
      );
    } catch (e) {
      debugPrint('IsometrikCallController: toggleLocalVideo error: $e');
    }
    notifyListeners();
  }

  /// Switches active camera between front and back.
  Future<void> flipCamera() async {
    if (!hasVideo ||
        !_localVideoEnabled ||
        _status == IsometrikCallStatus.ended ||
        _cameraFlipInProgress) {
      return;
    }

    _cameraFlipInProgress = true;
    final local = _liveKit.currentRoom?.localParticipant;
    if (local == null) {
      _cameraFlipInProgress = false;
      return;
    }
    final targetIsFront = !_isFrontCamera;
    final targetPosition = targetIsFront
        ? CameraPosition.front
        : CameraPosition.back;
    try {
      // Prefer native track camera switch for a seamless in-call flip.
      final localTrack = _firstLocalVideoTrack(local);
      if (localTrack != null) {
        await localTrack.setCameraPosition(targetPosition);
      } else {
        // Fallback: restart camera publication with target side.
        await local.setCameraEnabled(
          true,
          cameraCaptureOptions: CameraCaptureOptions(
            cameraPosition: targetPosition,
          ),
        );
      }
      _isFrontCamera = targetIsFront;
    } catch (e) {
      debugPrint('IsometrikCallController: flipCamera error: $e');
    } finally {
      _cameraFlipInProgress = false;
      notifyListeners();
    }
  }

  /// End the call: disconnect media, end CallKit, leave meeting.
  Future<void> endCall() async {
    if (_status == IsometrikCallStatus.ended) return;
    _setStatus(IsometrikCallStatus.ended);
    _isMinimized = false;
    await _disconnectMedia();
    try {
      await sdk.endNativeCall();
    } catch (_) {}
    try {
      await sdk.leaveMeetingOnce(meetingId);
    } catch (_) {}
  }

  /// Send a video upgrade request to the peer (MQTT publishMessage).
  Future<void> requestVideoUpgrade() async {
    if (_publishBusy || meetingId.isEmpty) return;
    _publishBusy = true;
    notifyListeners();
    try {
      await sdk.publishVideoUpgradeRequest(meetingId: meetingId);
    } catch (e) {
      debugPrint('IsometrikCallController: requestVideoUpgrade error: $e');
    } finally {
      _publishBusy = false;
      notifyListeners();
    }
  }

  /// Accept or decline an incoming video upgrade request.
  Future<void> respondToVideoUpgrade({required bool accept}) async {
    if (_publishBusy || meetingId.isEmpty) return;
    _publishBusy = true;
    notifyListeners();

    try {
      if (accept) {
        final granted = await _ensureRequiredPermissionsForVideoUpgrade();
        if (!granted) return;
        await sdk.publishVideoUpgradeAccepted(meetingId: meetingId);
        hasVideo = true;
        _localVideoEnabled = true;
        await _syncLocalMediaState();
      } else {
        await sdk.publishVideoUpgradeRejected(meetingId: meetingId);
      }
      _videoUpgradeRequest = null;
    } catch (e) {
      debugPrint('IsometrikCallController: respondToVideoUpgrade error: $e');
    } finally {
      _publishBusy = false;
      notifyListeners();
    }
  }

  /// Video upgrade is only allowed when both microphone and camera are granted.
  Future<bool> _ensureRequiredPermissionsForVideoUpgrade() async {
    final previousHasVideo = hasVideo;
    hasVideo = true;
    final granted = await _ensureRequiredPermissions();
    if (!granted) {
      hasVideo = previousHasVideo;
    }
    return granted;
  }

  Future<void> _syncLocalMediaState() async {
    if (_status == IsometrikCallStatus.ended) return;
    final local = _liveKit.currentRoom?.localParticipant;
    if (local == null) return;
    try {
      await local.setCameraEnabled(
        hasVideo && _localVideoEnabled,
        cameraCaptureOptions: CameraCaptureOptions(
          cameraPosition: _isFrontCamera
              ? CameraPosition.front
              : CameraPosition.back,
        ),
      );
    } catch (e) {
      debugPrint('IsometrikCallController: syncLocalMediaState error: $e');
    }
  }

  Future<void> _syncLocalAudioState({bool syncNativeMute = false}) async {
    if (_status == IsometrikCallStatus.ended) return;
    final room = _liveKit.currentRoom;
    final local = room?.localParticipant;
    if (local == null || room == null) return;
    try {
      await local.setMicrophoneEnabled(!_muted);
      await _applySpeakerRoute();
      if (syncNativeMute) {
        await _syncNativeCallUiIndicators();
      }
    } catch (e) {
      debugPrint('IsometrikCallController: syncLocalAudioState error: $e');
    }
  }

  /// Keeps OS call mute UI (CallKit / notification actions) aligned with [isMuted]
  /// shown on [IsometrikCallPage]. Speaker route sync lives in [_applySpeakerRoute].
  Future<void> _syncNativeCallUiIndicators() async {
    if (_status == IsometrikCallStatus.ended || !sdk.invokesNativeCallBridge) {
      return;
    }
    _nativeMuteSyncDepth++;
    try {
      await sdk.native.setMute(_muted);
    } catch (_) {
    } finally {
      _nativeMuteSyncDepth--;
    }
  }

  LocalVideoTrack? _firstLocalVideoTrack(LocalParticipant participant) {
    for (final publication in participant.videoTrackPublications) {
      final track = publication.track;
      if (track is LocalVideoTrack) return track;
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // Screen share
  // ---------------------------------------------------------------------------

  /// Starts or stops sharing this device's screen.
  ///
  /// Returns a short user-facing message when the request could not be
  /// completed (e.g. consent denied), otherwise `null`.
  Future<String?> toggleScreenShare() =>
      setScreenShareEnabled(!isScreenSharing);

  /// Android: MediaProjection consent → `mediaProjection` foreground service →
  /// publish. iOS: opens the ReplayKit broadcast picker; LiveKit publishes when
  /// the broadcast extension starts (requires the host app's Broadcast Upload
  /// Extension + `RTCAppGroupIdentifier` / `RTCScreenSharingExtension` keys).
  Future<String?> setScreenShareEnabled(bool enabled) async {
    if (!isScreenShareSupported) return 'Screen sharing is not supported here.';
    if (_screenShareBusy) return null;
    final local = _liveKit.currentRoom?.localParticipant;
    if (enabled &&
        (local == null || _status != IsometrikCallStatus.connected)) {
      return 'Screen sharing is available once the call connects.';
    }
    _screenShareBusy = true;
    _safeNotify();
    try {
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        return await _setIosScreenShare(enabled, local);
      }
      return await _setAndroidScreenShare(enabled, local);
    } catch (e) {
      debugPrint(
        'IsometrikCallController: setScreenShareEnabled($enabled): $e',
      );
      if (enabled) await _stopAndroidCaptureService();
      return enabled
          ? 'Could not start screen sharing.'
          : 'Could not stop screen sharing.';
    } finally {
      _screenShareBusy = false;
      _safeNotify();
    }
  }

  Future<String?> _setAndroidScreenShare(
    bool enabled,
    LocalParticipant? local,
  ) async {
    if (!enabled) {
      await local?.setScreenShareEnabled(false);
      await _stopAndroidCaptureService();
      return null;
    }
    // Consent first: Android 14 refuses a mediaProjection FGS without it.
    // ignore: experimental_member_use
    final granted = await Hardware.instance.requestCapturePermission();
    if (!granted) return 'Screen sharing permission was denied.';
    // Completes only after the service called startForeground, so WebRTC's
    // getMediaProjection does not hit the API 34+ SecurityException.
    _androidCaptureServiceRunning = true;
    await sdk.native.startScreenCaptureService();
    if (_status == IsometrikCallStatus.ended) {
      await _stopAndroidCaptureService();
      return null;
    }
    await local!.setScreenShareEnabled(
      true,
      screenShareCaptureOptions: _screenShareCaptureOptions,
    );
    return null;
  }

  Future<String?> _setIosScreenShare(
    bool enabled,
    LocalParticipant? local,
  ) async {
    if (!enabled) {
      if (!BroadcastManager().isBroadcasting) {
        await local?.setScreenShareEnabled(false);
        return null;
      }
      // Ask the extension to finish (it must observe `iOS_BroadcastRequestStop`).
      // LiveKit unpublishes the track once the extension reports it stopped.
      await BroadcastManager().requestStop();
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      if (BroadcastManager().isBroadcasting) {
        // Extension without the stop observer: fall back to the system picker.
        await BroadcastManager().requestActivation();
      }
      return null;
    }
    // Opens the broadcast picker when not yet broadcasting.
    await local!.setScreenShareEnabled(
      true,
      screenShareCaptureOptions: _screenShareCaptureOptions,
    );
    return null;
  }

  Future<void> _stopAndroidCaptureService() async {
    if (!_androidCaptureServiceRunning) return;
    _androidCaptureServiceRunning = false;
    try {
      await sdk.native.stopScreenCaptureService();
    } catch (e) {
      debugPrint('IsometrikCallController: stopScreenCaptureService: $e');
    }
  }

  void _onBroadcastStateChanged() => _safeNotify();

  /// Records shares already live when we connected (late joiners).
  void _seedScreenShares(Room room) {
    _screenShareStartedAt.clear();
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final participant in room.remoteParticipants.values) {
      final hasShare =
          participant.getTrackPublicationBySource(
            TrackSource.screenShareVideo,
          ) !=
          null;
      if (hasShare) _screenShareStartedAt[participant.identity] = now;
    }
  }

  /// A remote participant started presenting. If this device is sharing,
  /// hand over: stop the local share quietly (no system popup).
  void _onRemoteScreenSharePublished(RemoteParticipant remote) {
    final now = DateTime.now().millisecondsSinceEpoch;
    _screenShareStartedAt[remote.identity] = now;
    if (!isScreenSharing) return;

    final localIdentity = _liveKit.currentRoom?.localParticipant?.identity;
    final localAt = localIdentity == null
        ? null
        : _screenShareStartedAt[localIdentity];
    final simultaneous = localAt != null && now - localAt < _shareRaceWindowMs;
    if (simultaneous &&
        localIdentity != null &&
        localIdentity.compareTo(remote.identity) > 0) {
      // Both started at almost the same moment; the tie-break keeps ours and
      // the other device stops its share. Keep showing ours until then.
      _screenShareStartedAt[remote.identity] = localAt - 1;
      return;
    }
    unawaited(_stopLocalShareForTakeover());
  }

  /// Stops the local share because someone else took over. Unlike the Stop
  /// button this never falls back to the iOS broadcast picker.
  Future<void> _stopLocalShareForTakeover() async {
    if (_screenShareBusy) return;
    _screenShareBusy = true;
    _safeNotify();
    try {
      final local = _liveKit.currentRoom?.localParticipant;
      // Unpublish right away so the controls reset and peers switch over.
      await local?.setScreenShareEnabled(false);
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        if (BroadcastManager().isBroadcasting) {
          // The broadcast extension ends ReplayKit silently on this request.
          await BroadcastManager().requestStop();
        }
      } else {
        await _stopAndroidCaptureService();
      }
    } catch (e) {
      debugPrint('IsometrikCallController: stop share on takeover: $e');
    } finally {
      _screenShareBusy = false;
      _safeNotify();
    }
  }

  /// Rebuild the call UI as soon as tracks change instead of waiting for the
  /// 1s timer tick, and keep remote screen shares at full quality.
  void _bindRoomListener(Room room) {
    unawaited(_roomListener?.dispose());
    final listener = room.createListener();
    _roomListener = listener;
    listener
      ..on<TrackSubscribedEvent>((e) {
        if (e.publication.isScreenShare) {
          // Adaptive stream can pause a share before its tile has a size.
          unawaited(e.publication.enable());
          unawaited(e.publication.setVideoQuality(VideoQuality.HIGH));
        }
        _safeNotify();
      })
      ..on<TrackUnsubscribedEvent>((_) => _safeNotify())
      ..on<TrackPublishedEvent>((e) {
        if (e.publication.source == TrackSource.screenShareVideo) {
          _onRemoteScreenSharePublished(e.participant);
        }
        _safeNotify();
      })
      ..on<TrackUnpublishedEvent>((e) {
        if (e.publication.source == TrackSource.screenShareVideo) {
          _screenShareStartedAt.remove(e.participant.identity);
        }
        _safeNotify();
      })
      ..on<TrackMutedEvent>((_) => _safeNotify())
      ..on<TrackUnmutedEvent>((_) => _safeNotify())
      ..on<LocalTrackPublishedEvent>((e) {
        if (e.publication.source == TrackSource.screenShareVideo) {
          _screenShareStartedAt[e.participant.identity] =
              DateTime.now().millisecondsSinceEpoch;
        }
        _safeNotify();
      })
      ..on<LocalTrackUnpublishedEvent>((e) {
        // Covers the system "Stop sharing" action and track end.
        if (e.publication.isScreenShare) {
          _screenShareStartedAt.remove(e.participant.identity);
          unawaited(_stopAndroidCaptureService());
        }
        _safeNotify();
      })
      // Drives the speaking indicator on camera-off tiles.
      ..on<ActiveSpeakersChangedEvent>((_) => _safeNotify())
      ..on<ParticipantConnectedEvent>((_) {
        _scheduleMembersRefetch();
        _safeNotify();
      })
      ..on<ParticipantDisconnectedEvent>((e) {
        _screenShareStartedAt.remove(e.participant.identity);
        _scheduleMembersRefetch();
        _safeNotify();
      });
    _seedScreenShares(room);
  }

  /// Single teardown path for LiveKit media + screen-share resources.
  Future<void> _disconnectMedia() async {
    final listener = _roomListener;
    _roomListener = null;
    await listener?.dispose();
    _screenShareStartedAt.clear();
    await _stopAndroidCaptureService();
    // Without this the ReplayKit broadcast (red status bar) outlives the call.
    if (defaultTargetPlatform == TargetPlatform.iOS &&
        _liveKit.currentRoom != null &&
        BroadcastManager().isBroadcasting) {
      try {
        await BroadcastManager().requestStop();
      } catch (_) {}
    }
    await _liveKit.disconnect();
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  /// Handle incoming call acceptance — call accept API, then connect media.
  /// Typically called by the SDK's auto handler; exposed for manual use.
  Future<void> handleIncomingAccepted() async {
    _setStatus(IsometrikCallStatus.connecting);
    final r = await sdk.acceptCall(meetingId: meetingId);
    switch (r) {
      case IsometrikSuccess(:final data):
        rtcToken = data.rtcToken;
        await _connectAndPublish();
      case IsometrikFailure():
        _setStatus(IsometrikCallStatus.ended);
    }
  }

  /// Marks the call UI as minimized/restored.
  void setMinimized(bool value) {
    if (_isMinimized == value) return;
    _isMinimized = value;
    notifyListeners();
  }

  /// Persists floating window drag position so it can be restored.
  void setMinimizedWindowOffset(Offset value) {
    if (_minimizedWindowOffset == value) return;
    _minimizedWindowOffset = value;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _syncOutgoingRingback();
    _tick?.cancel();
    _audioRoutesRefreshTimer?.cancel();
    _membersRefetchTimer?.cancel();
    unawaited(_hardwareDeviceSub?.cancel());
    unawaited(_mqttSub?.cancel());
    unawaited(_nativeSub?.cancel());
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      BroadcastManager().removeListener(_onBroadcastStateChanged);
    }
    if (sdk.meetingRouterContext.uiMeetingId == meetingId) {
      sdk.meetingRouterContext.uiMeetingId = null;
    }
    unawaited(_disconnectMedia());
    super.dispose();
  }
}
