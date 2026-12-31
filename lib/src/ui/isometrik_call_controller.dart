import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleListener, AppLifecycleState;
import 'package:livekit_client/livekit_client.dart';
// Not exported from the barrel; same import the LiveKit example app uses.
// ignore: implementation_imports
import 'package:livekit_client/src/managers/broadcast_manager.dart';
import 'package:permission_handler/permission_handler.dart';

import '../api/isometrik_api_error.dart';
import '../configuration/isometrik_call_configuration.dart';
import '../livekit_session_manager.dart';
import '../models/models.dart';
import '../platform/isometrik_flutter_call_facade.dart';
import '../router/isometrik_meeting_router.dart';
import '../sdk/isometrik_call_sdk.dart';
import '../utils/isometrik_log.dart';
import '../utils/member_event.dart';

const String _tag = 'CallController';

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

/// Something worth a short toast during a call. See
/// [IsometrikCallController.notices].
enum IsometrikCallNoticeKind {
  /// The other person declined your request to switch to video.
  videoRequestDeclined,

  /// Your request to switch to video got no answer in time.
  videoRequestTimedOut,

  /// Someone joined a group call.
  participantJoined,

  /// Someone left a group call.
  participantLeft,

  /// Someone invited to a group call declined.
  inviteeDeclined,
}

/// One event on [IsometrikCallController.notices].
@immutable
class IsometrikCallNotice {
  const IsometrikCallNotice(
    this.kind, {
    this.participantIdentity,
    this.participantName,
  });

  final IsometrikCallNoticeKind kind;

  /// LiveKit identity / member id of the person concerned, when known.
  final String? participantIdentity;

  /// Display name from the media session or MQTT payload, when known.
  final String? participantName;

  @override
  String toString() =>
      'IsometrikCallNotice(${kind.name}, ${participantName ?? participantIdentity})';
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
    this.publishingAlreadyStarted = false,
    IsometrikCallStatus initialStatus = IsometrikCallStatus.calling,
  }) : _status = initialStatus,
       _startedAt = DateTime.now(),
       _everHadVideo = hasVideo {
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

  /// Publishing was already authorized (v2 join / group create, or the host
  /// backend called publish/start for the token): connecting skips the SDK's
  /// `startPublishing` request.
  final bool publishingAlreadyStarted;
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

  final DateTime _startedAt;
  DateTime? _connectedAt;
  Timer? _tick;
  final ValueNotifier<Duration> _callDuration = ValueNotifier<Duration>(
    Duration.zero,
  );

  /// When media connected; `null` until then.
  DateTime? get connectedAt => _connectedAt;

  /// Talk time, updated every second while connected. Bind timer labels to
  /// this (e.g. with a `ValueListenableBuilder`).
  ValueListenable<Duration> get callDuration => _callDuration;

  final _StateNotifier _stateChanges = _StateNotifier();

  /// Like listening to the controller itself, minus the once-a-second timer
  /// tick: fires only when call state changes. Heavy UIs (video grids) should
  /// listen here and show the timer with [callDuration].
  ///
  /// Listeners added to the controller directly still get a notification
  /// every second while connected, as before, so UIs that show [elapsed]
  /// keep ticking.
  Listenable get stateChanges => _stateChanges;

  /// Media is up: status `connected` and the call clock starts.
  void _markConnected() {
    final connectedAt = DateTime.now();
    _connectedAt = connectedAt;
    _setStatus(IsometrikCallStatus.connected);

    _tick?.cancel();
    _callDuration.value = Duration.zero;
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      _callDuration.value = DateTime.now().difference(connectedAt);
      // Timer tick for direct listeners only ([elapsed] UIs); [stateChanges]
      // listeners are not rebuilt by the clock.
      if (!_disposed && hasListeners) super.notifyListeners();
    });
  }

  /// Test hook: behave as if media just connected.
  @visibleForTesting
  void debugMarkConnected() => _markConnected();

  @override
  void notifyListeners() {
    _registerGroupIfNeeded();
    super.notifyListeners();
    _stateChanges.notify();
  }

  bool _groupRegistered = false;

  /// Once this call has more than two people, one invitee declining must no
  /// longer end it (also for calls that started 1:1 or were joined from a
  /// list).
  void _registerGroupIfNeeded() {
    if (_groupRegistered || !isMultiParty) return;
    _groupRegistered = true;
    sdk.registerGroupCall(meetingId);
  }

  /// Formatted elapsed time since connected (e.g. "01:23" or "01:02:03").
  String get elapsed {
    final ca = _connectedAt;
    if (ca == null) return '';
    return formatDuration(DateTime.now().difference(ca));
  }

  /// `mm:ss`, or `hh:mm:ss` from one hour.
  static String formatDuration(Duration d) {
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
    IsometrikCallStatus.connected => isReconnecting ? 'Reconnecting…' : elapsed,
    IsometrikCallStatus.ended => 'Call Ended',
  };

  // ---------------------------------------------------------------------------
  // Connection health
  // ---------------------------------------------------------------------------

  /// How long a 1:1 call waits for the other person to (re)join the media
  /// room before it ends. Covers a crashed, killed or offline phone, which
  /// sends no "left" event (a normal hang-up ends the call at once).
  @visibleForTesting
  static Duration peerLostTimeout = const Duration(seconds: 30);

  bool _selfReconnecting = false;
  bool _peerDropped = false;
  Timer? _peerWatchdog;

  /// The connection is being restored: ours (the network changed and media
  /// is reconnecting) or, on a 1:1 call, the other person's. The call screen
  /// shows [IsometrikCallStrings.reconnecting] instead of the timer.
  bool get isReconnecting =>
      _status == IsometrikCallStatus.connected &&
      (_selfReconnecting || _peerDropped);

  void _setSelfReconnecting(bool value) {
    if (_selfReconnecting == value) return;
    _selfReconnecting = value;
    _safeNotify();
  }

  /// 1:1 with nobody else in the room: end the call unless someone joins
  /// within [peerLostTimeout]. [dropped]: they were there and left.
  void _armPeerWatchdog({required bool dropped}) {
    if (isMultiParty || _status != IsometrikCallStatus.connected) return;
    _peerWatchdog?.cancel();
    _peerWatchdog = Timer(peerLostTimeout, () {
      _peerWatchdog = null;
      if (isMultiParty || _status != IsometrikCallStatus.connected) return;
      if (_boundRoom?.remoteParticipants.isNotEmpty ?? false) return;
      IsometrikLog.w(_tag, '[$meetingId] the other person did not come back');
      _endWith(
        IsometrikCallEndReason.completed,
        native: IsometrikNativeEndReason.failed,
        tone: IsometrikCallTone.ended,
      );
    });
    if (_peerDropped != dropped) {
      _peerDropped = dropped;
      _safeNotify();
    }
  }

  void _disarmPeerWatchdog() {
    _peerWatchdog?.cancel();
    _peerWatchdog = null;
    if (_peerDropped) {
      _peerDropped = false;
      _safeNotify();
    }
  }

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

  /// The mic sends audio: not muted by the user and the call not on hold.
  bool get _micShouldBeOn => !_muted && !_onHold;

  // ---------------------------------------------------------------------------
  // Hold
  // ---------------------------------------------------------------------------

  /// LiveKit data topic that tells the others `{"onHold": true|false}`.
  static const String holdDataTopic = 'isometrik.hold';

  bool _onHold = false;

  /// This user put the call on hold: their mic, camera and screen share are
  /// paused and they hear / see nobody. See [setHold].
  bool get isOnHold => _onHold;

  bool _holdBusy = false;

  /// True while a hold / resume is being applied.
  bool get isHoldBusy => _holdBusy;

  /// Identities of remote participants who put the call on hold.
  final Set<String> _remoteHeld = <String>{};

  /// Whether [identity] (a remote participant) has put the call on hold.
  bool isParticipantOnHold(String identity) => _remoteHeld.contains(identity);

  /// A remote participant in the room has put the call on hold (1:1: the
  /// other person put you on hold).
  /// Participants who leave are dropped from the set.
  bool get isRemoteOnHold => _remoteHeld.isNotEmpty;

  /// Hold is possible once media is connected.
  bool get canHold => _status == IsometrikCallStatus.connected && _mediaUp;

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
        // A screen share is not a camera: sharing from an audio call keeps
        // the audio layout (remote shares have their own layout).
        if (publication.isScreenShare) continue;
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

  /// The other person asked to switch this audio call to video; show an
  /// accept / decline prompt and answer with [respondToVideoUpgrade].
  IsometrikMeeting? get videoUpgradeRequest => _videoUpgradeRequest;

  bool _publishBusy = false;
  bool get isPublishBusy => _publishBusy;

  bool _videoUpgradePending = false;
  Timer? _videoUpgradeTimeout;

  /// How long a switch-to-video request waits for an answer.
  static const Duration videoUpgradeRequestTimeout = Duration(seconds: 30);

  /// This device asked the other person to switch to video and is waiting.
  bool get isVideoUpgradePending => _videoUpgradePending;

  /// What the camera button does on an audio call (from the SDK configuration).
  IsometrikVideoUpgradeMode get videoUpgradeMode => sdk.videoUpgradeMode;

  /// The camera button should be offered: always on video calls; on audio
  /// calls unless [IsometrikVideoUpgradeMode.disabled].
  bool get canToggleCamera =>
      _status != IsometrikCallStatus.ended &&
      (hasVideo || videoUpgradeMode != IsometrikVideoUpgradeMode.disabled);

  /// Video was used at some point (for [IsometrikCallLogEntry.isVideo]).
  bool _everHadVideo;

  /// Speaker was switched on once because video started.
  bool _autoSpeakerForVideoDone = false;

  /// Camera turned off because the app went to the background; turned back
  /// on when it returns.
  bool _cameraPausedInBackground = false;
  AppLifecycleListener? _lifecycleListener;

  // ---------------------------------------------------------------------------
  // Notices
  // ---------------------------------------------------------------------------

  final StreamController<IsometrikCallNotice> _notices =
      StreamController<IsometrikCallNotice>.broadcast();

  /// Short-lived events (video request declined, someone joined / left…).
  /// [IsometrikCallPage] shows them as toasts.
  Stream<IsometrikCallNotice> get notices => _notices.stream;

  void _notice(IsometrikCallNotice notice) {
    if (_disposed || _notices.isClosed) return;
    _notices.add(notice);
  }

  // ---------------------------------------------------------------------------
  // End bookkeeping (call log, CallKit end reason, tones)
  // ---------------------------------------------------------------------------

  IsometrikCallEndReason? _endReason;
  IsometrikNativeEndReason _nativeEndReason = IsometrikNativeEndReason.local;

  /// The server already ended the meeting: nothing to leave.
  bool _skipLeave = false;

  /// [endCall] `keepMembership`: stop publishing instead of leaving.
  bool _keepMembership = false;
  IsometrikCallTone? _toneOnEnd;
  Future<void>? _cleanupFuture;
  bool _toneActive = false;
  bool _ongoingServiceRunning = false;

  /// Why the call ended; `null` while it is still running.
  IsometrikCallEndReason? get endReason =>
      _status == IsometrikCallStatus.ended ? _endReason : null;

  IsometrikCallEndReason _defaultEndReason() {
    if (_connectedAt != null) return IsometrikCallEndReason.completed;
    return isOutgoing
        ? IsometrikCallEndReason.cancelled
        : IsometrikCallEndReason.completed;
  }

  /// Records why the call is ending (first caller wins) and ends it.
  void _endWith(
    IsometrikCallEndReason reason, {
    IsometrikNativeEndReason native = IsometrikNativeEndReason.local,
    bool skipLeave = false,
    IsometrikCallTone? tone,
  }) {
    if (_status == IsometrikCallStatus.ended) return;
    _endReason ??= reason;
    _nativeEndReason = native;
    _skipLeave = _skipLeave || skipLeave;
    _toneOnEnd ??= tone;
    _setStatus(IsometrikCallStatus.ended);
  }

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
  StreamSubscription<List<MediaDevice>>? _hardwareDeviceSub;
  Timer? _audioRoutesRefreshTimer;

  /// Runs for [audioRouteSettleTime] after the user (or a newly connected
  /// headset) changes the output. Route reports from the OS during that time
  /// describe the switch half-done, so they must not flip [isSpeaker] back.
  Timer? _routeSettleTimer;
  bool get _routeSettling => _routeSettleTimer?.isActive ?? false;

  /// How long native route reports are ignored after a route change.
  @visibleForTesting
  static Duration audioRouteSettleTime = const Duration(milliseconds: 1500);

  /// Sets LiveKit's speaker preference. Replaced in tests.
  @visibleForTesting
  static Future<void> Function(bool preferred, bool force)
  debugSetSpeakerOutputPreferred = _setLiveKitSpeakerOutput;

  /// Treats media as up without a LiveKit room (tests).
  @visibleForTesting
  bool debugMediaUp = false;

  bool get _mediaUp => debugMediaUp || _liveKit.currentRoom != null;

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

  /// Someone else on this call added people (they rang, declined or joined).
  /// Stays set, so the call stays a group call after they leave again.
  bool _othersInvited = false;

  void _markOthersInvited() {
    if (_othersInvited) return;
    _othersInvited = true;
    IsometrikLog.d(_tag, '[$meetingId] people were added to this call');
  }

  /// More than two people: a group call, a 1:1 that had people added (here
  /// or by someone else on it), or a room with several remotes.
  bool get isMultiParty =>
      isGroupCall ||
      _addedParticipants ||
      _othersInvited ||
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

  /// Dedupes overlapping [refreshIosAudioAfterAppForegrounded] / `iosAppBecameActive` bursts.
  DateTime? _lastIosForegroundAudioRefresh;

  /// After handoff, native must not re-`setCategory` (LiveKit owns the session).
  bool _iosLiveKitAudioHandoffDone = false;

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  void _attach() {
    sdk.meetingRouterContext.uiMeetingId = meetingId;
    _registerGroupIfNeeded();
    try {
      _lifecycleListener = AppLifecycleListener(
        onStateChange: _onAppLifecycleChanged,
      );
    } catch (_) {
      // No widgets binding (pure Dart tests) — nothing to observe.
    }
    unawaited(_updateOngoingCallService());
    // The caller hears ringback from the moment the call is placed (WhatsApp,
    // Teams), not only once the other phone reports "Ringing": that report
    // can be late, or never come when the other phone is offline.
    if (isOutgoing &&
        (_status == IsometrikCallStatus.calling ||
            _status == IsometrikCallStatus.ringing)) {
      unawaited(_startTone(IsometrikCallTone.ringback));
    }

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
    // LiveKit defaults to the loudspeaker; tell it the call's choice before
    // connect so an audio call never starts on the speaker.
    unawaited(_setLiveKitSpeaker(_speaker));
    unawaited(refreshAudioRoutes());

    // Optional SDK-level preflight so iOS system permission prompts can be
    // shown as soon as call intent starts (outgoing create / incoming accept).
    if (preflightPermissionsOnInit) {
      unawaited(preflightPermissionsIfNeeded());
    }

    // Incoming-accepted: immediately start connecting media.
    if (_status == IsometrikCallStatus.connecting) {
      _connectAndPublish();
    } else if (isOutgoing &&
        isMultiParty &&
        publishingAlreadyStarted &&
        (_status == IsometrikCallStatus.calling ||
            _status == IsometrikCallStatus.ringing)) {
      // v2 group create: creator token is already publishing (web parity).
      _connectAndPublish();
    } else if (isOutgoing && preconnectWhileRinging) {
      _preconnectOutgoing();
    }

    // iOS / incoming: CallKit may activate AVAudioSession before our EventChannel
    // listener is attached (PushKit terminated wake). Mirrors `callAudioSessionActivated`.
    // Outgoing uses the same event once media connects; skip avoid redundant polling.
    if (defaultTargetPlatform == TargetPlatform.iOS && !isOutgoing) {
      unawaited(_iosAudioRecoveryWhenCallKitSessionReady());
    }
  }

  /// Warm up the LiveKit connection while an outgoing call rings (the web
  /// SDK pre-connects too), so media is up sooner once it is answered.
  @visibleForTesting
  static bool preconnectWhileRinging = true;

  void _preconnectOutgoing() {
    final token = rtcToken;
    final url = sdk.configuration?.streamingUrl;
    if (token == null || token.isEmpty || url == null || url.isEmpty) return;
    unawaited(() async {
      try {
        await _liveKit.prepare(url: url, token: token);
      } catch (e) {
        IsometrikLog.w(_tag, '[$meetingId] LiveKit prepare failed', e);
      }
    }());
  }

  void _onMqttEvent(IsometrikRoutedMeetingEvent e) {
    final mid = e.meeting.meetingId;
    if (mid == null || mid != meetingId) return;

    switch (e) {
      case IsometrikRoutedCallRinging():
        if (_status == IsometrikCallStatus.calling) {
          _setStatus(IsometrikCallStatus.ringing);
        } else if (_status == IsometrikCallStatus.connected ||
            _status == IsometrikCallStatus.connecting) {
          // Someone added to this live call is ringing. The call keeps its
          // timer; everyone on it learns the call grew.
          _onInviteeRinging(e.meeting);
        }
      case IsometrikRoutedRemotePublishingStarted():
        // Remote user published — our turn to connect & publish.
        _connectAndPublish();
      case IsometrikRoutedMeetingEnded():
        IsometrikLog.d(_tag, '[$meetingId] meeting ended by server');
        final wasConnected = _connectedAt != null;
        _endWith(
          !wasConnected && isOutgoing
              ? IsometrikCallEndReason.noAnswer
              : IsometrikCallEndReason.completed,
          native: wasConnected || !isOutgoing
              ? IsometrikNativeEndReason.remoteEnded
              : IsometrikNativeEndReason.unanswered,
          skipLeave: true,
          tone: wasConnected ? IsometrikCallTone.ended : null,
        );
      case IsometrikRoutedMemberLeftOrRejected():
        _onMemberLeftOrRejected(e.meeting);
      case IsometrikRoutedVideoUpgradeRequest():
        if (_videoUpgradePending) {
          // Both asked at once: that is a yes from each side.
          _videoUpgradeRequest = e.meeting;
          unawaited(respondToVideoUpgrade(accept: true));
          return;
        }
        _videoUpgradeRequest = e.meeting;
        notifyListeners();
      case IsometrikRoutedVideoUpgradeRejected():
        _videoUpgradeRequest = null;
        if (_videoUpgradePending) {
          _clearVideoUpgradePending();
          _notice(
            const IsometrikCallNotice(
              IsometrikCallNoticeKind.videoRequestDeclined,
            ),
          );
        }
        notifyListeners();
      case IsometrikRoutedVideoUpgradeCancelled():
        // The requester withdrew (or their request timed out).
        _videoUpgradeRequest = null;
        notifyListeners();
      case IsometrikRoutedVideoUpgradeAccepted():
        _videoUpgradeRequest = null;
        if (!_videoUpgradePending) {
          // Accepted after this side cancelled or the request timed out:
          // the camera stays off.
          IsometrikLog.d(_tag, '[$meetingId] late video accept ignored');
          notifyListeners();
          return;
        }
        _clearVideoUpgradePending();
        unawaited(_enableVideo());
      default:
        break;
    }
  }

  bool _isLocalMemberLeftEvent(IsometrikMeeting meeting) =>
      isLocalMemberEvent(meeting, sdk.meetingRouterContext.currentUserId);

  void _onMemberLeftOrRejected(IsometrikMeeting meeting) {
    final action = meeting.meetingAction;
    if (_isLocalMemberLeftEvent(meeting)) {
      // This user left / declined — here (echo) or on another device.
      IsometrikLog.d(_tag, '[$meetingId] local leave/reject -> end call');
      _endWith(
        _defaultEndReason(),
        native: IsometrikNativeEndReason.remoteEnded,
        skipLeave: true,
      );
      return;
    }
    final who = _nameFromMeeting(meeting);
    final whoId = meeting.userId ?? meeting.senderId;
    if (action == IsometrikMeetingAction.joinRequestReject) {
      // On a live call the one declining can only be someone added later
      // (the other person already answered), even if this side never heard
      // them ring.
      if (_connectedAt != null && !isMultiParty) _markOthersInvited();
      if (isMultiParty) {
        // One invitee declined; everyone else stays on the call.
        _notice(
          IsometrikCallNotice(
            IsometrikCallNoticeKind.inviteeDeclined,
            participantIdentity: whoId,
            participantName: who,
          ),
        );
        _scheduleMembersRefetch();
        notifyListeners();
        return;
      }
      IsometrikLog.d(_tag, '[$meetingId] callee declined');
      _endWith(
        IsometrikCallEndReason.declined,
        native: IsometrikNativeEndReason.remoteEnded,
        tone: IsometrikCallTone.busy,
      );
      return;
    }
    if (!isMultiParty && _connectedAt != null) {
      // 1:1: the other person hung up.
      IsometrikLog.d(_tag, '[$meetingId] peer left 1:1 call');
      _endWith(
        IsometrikCallEndReason.completed,
        native: IsometrikNativeEndReason.remoteEnded,
        tone: IsometrikCallTone.ended,
      );
      return;
    }
    IsometrikLog.d(_tag, '[$meetingId] participant left, call continues');
    _scheduleMembersRefetch();
    notifyListeners();
  }

  /// A "ringing" report on a live call: from someone added to it (by anyone
  /// on the call), unless it is a late report from a person already here.
  void _onInviteeRinging(IsometrikMeeting meeting) {
    final sender = (meeting.senderId ?? meeting.userId)?.trim() ?? '';
    if (sender.isNotEmpty && _isInRoom(sender)) return;
    _markOthersInvited();
    _scheduleMembersRefetch();
    notifyListeners();
  }

  /// [userId] is a remote participant of the media room.
  bool _isInRoom(String userId) {
    final remotes =
        (_boundRoom ?? _liveKit.currentRoom)?.remoteParticipants.values;
    if (remotes == null) return false;
    for (final p in remotes) {
      final identity = p.identity.trim();
      if (identity == userId || identity.contains(userId)) return true;
    }
    return false;
  }

  static String? _nameFromMeeting(IsometrikMeeting m) {
    for (final v in <String?>[m.senderName, m.initiatorName]) {
      final t = v?.trim();
      if (t != null && t.isNotEmpty) return t;
    }
    return null;
  }

  void _onNativeEvent(IsometrikNativeCallEvent e) {
    if (e.type == 'callEnded') {
      // Ignore other calls (e.g. a declined call-waiting call).
      final callId = (e.payload['callId'] as String?)?.trim();
      if (callId != null && callId.isNotEmpty && callId != meetingId) return;
      final reason = (e.payload['reason'] as String?)?.trim();
      switch (reason) {
        case 'unanswered':
          _endWith(
            _connectedAt == null && isOutgoing
                ? IsometrikCallEndReason.noAnswer
                : _defaultEndReason(),
            native: IsometrikNativeEndReason.unanswered,
          );
        case 'failed':
          _endWith(
            IsometrikCallEndReason.failed,
            native: IsometrikNativeEndReason.failed,
          );
        case 'remoteEnded' || 'answeredElsewhere' || 'declinedElsewhere':
          _endWith(
            _defaultEndReason(),
            native: IsometrikNativeEndReason.remoteEnded,
            skipLeave: true,
          );
        default:
          // Hung up from the system call UI / notification.
          _endWith(_defaultEndReason());
      }
      return;
    }
    if (e.type == 'ongoingCallHangUp') {
      // Android "Hang up" action on the ongoing-call notification.
      final callId = (e.payload['callId'] as String?)?.trim();
      if (callId != null && callId.isNotEmpty && callId != meetingId) return;
      unawaited(endCall());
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
            await local.setMicrophoneEnabled(_micShouldBeOn);
          } catch (err) {
            IsometrikLog.w(_tag, 'native mute sync error: $err');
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
      // Mid-switch reports (ours or LiveKit's reconfiguring) are not the
      // user's choice; the settle timer re-reads the final route.
      // Before media is up the OS reports its default route, not the call's.
      if (_routeSettling || !_mediaUp) return;
      if (_speaker == raw) return;
      // Changed outside the app (Control Center, headset button): follow it,
      // and tell LiveKit so it stops forcing the old route.
      _speaker = raw;
      _userAudioRoute = null;
      notifyListeners();
      unawaited(() async {
        try {
          await _setLiveKitSpeaker(_speaker);
        } catch (err) {
          IsometrikLog.w(_tag, 'speakerUpdated → LiveKit error: $err');
        }
      }());
    }
  }

  void _setStatus(IsometrikCallStatus s) {
    if (_status == s || _status == IsometrikCallStatus.ended) return;
    _status = s;
    switch (s) {
      case IsometrikCallStatus.ringing:
        if (isOutgoing) unawaited(_startTone(IsometrikCallTone.ringback));
      case IsometrikCallStatus.connected:
        unawaited(_stopTone());
      case IsometrikCallStatus.ended:
        _cleanupFuture ??= _cleanupAfterEnded();
      case IsometrikCallStatus.calling || IsometrikCallStatus.connecting:
        break;
    }
    _safeNotify();
  }

  Future<void> _cleanupAfterEnded() async {
    if (_endedCleanupStarted) return;
    _endedCleanupStarted = true;
    final endedAt = DateTime.now();
    final reason = _endReason ??= _defaultEndReason();
    _clearVideoUpgradePending();
    _videoUpgradeRequest = null;
    _iosLiveKitAudioHandoffDone = false;
    _isMinimized = false;
    _tick?.cancel();
    _peerWatchdog?.cancel();
    _selfReconnecting = false;
    _peerDropped = false;

    // Leave before anything async: it marks the meeting as ended in the SDK,
    // so the native `callEnded` echo sends no second leave / reject.
    Future<void>? leave;
    if (!_skipLeave && _keepMembership) {
      // Still a member: the user can rejoin (scheduled calls).
      leave = sdk
          .stopPublishing(meetingId: meetingId)
          .then<void>(
            (r) {
              if (r case IsometrikFailure(:final error)) {
                IsometrikLog.w(
                  _tag,
                  '[$meetingId] stop publishing failed',
                  error,
                );
              }
            },
            onError: (Object e) {
              IsometrikLog.w(_tag, '[$meetingId] stop publishing failed', e);
            },
          );
    } else if (!_skipLeave) {
      leave = sdk.leaveMeetingOnce(meetingId).catchError((Object e) {
        IsometrikLog.w(_tag, '[$meetingId] leave failed', e);
      });
    }
    // Never connected and no end tone to follow: give the audio session back
    // (iOS), or other apps stay ducked after a cancelled call.
    final endTone = _toneOnEnd;
    await _stopTone(
      restoreAudioMode:
          _connectedAt == null && (endTone == null || !_toneEnabled(endTone)),
    );
    try {
      await _disconnectMedia();
    } catch (_) {}
    await _stopOngoingCallService();
    // Idempotent on native side; safe for remote-ended and local-ended paths.
    try {
      await sdk.endNativeCall(reason: _nativeEndReason, meetingId: meetingId);
    } catch (_) {}
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      try {
        await sdk.native.endIosVoipCallAudio();
      } catch (_) {}
    }
    final tone = _toneOnEnd;
    if (tone != null) await _startTone(tone);

    sdk.reportCallLog(
      IsometrikCallLogEntry(
        meetingId: meetingId,
        direction: isOutgoing
            ? IsometrikCallDirection.outgoing
            : IsometrikCallDirection.incoming,
        endReason: reason,
        startedAt: _startedAt,
        connectedAt: _connectedAt,
        endedAt: endedAt,
        isVideo: _everHadVideo,
        isGroup: isMultiParty,
        peerName: peerName,
        peerImageUrl: peerImageUrl,
      ),
    );
    await leave;
  }

  // ---------------------------------------------------------------------------
  // Tones / Android ongoing-call service
  // ---------------------------------------------------------------------------

  bool _toneEnabled(IsometrikCallTone tone) {
    final sounds = sdk.callSounds;
    return switch (tone) {
      IsometrikCallTone.ringback => sounds.ringback,
      IsometrikCallTone.busy => sounds.busy,
      IsometrikCallTone.ended => sounds.callEnded,
    };
  }

  Future<void> _startTone(IsometrikCallTone tone) async {
    if (!_toneEnabled(tone)) return;
    // Ringback only while still dialling.
    if (tone == IsometrikCallTone.ringback &&
        (_toneActive || // Already ringing back: "Ringing" must not restart it.
            (_status != IsometrikCallStatus.ringing &&
                _status != IsometrikCallStatus.calling))) {
      return;
    }
    _toneActive = tone == IsometrikCallTone.ringback;
    await sdk.native.startCallTone(tone, speaker: _speaker);
  }

  /// [restoreAudioMode]: iOS gives back the audio session the tone player
  /// configured. Only when no call media will use it.
  Future<void> _stopTone({bool restoreAudioMode = false}) async {
    if (!_toneActive) return;
    _toneActive = false;
    await sdk.native.stopCallTone(restoreAudioMode: restoreAudioMode);
  }

  static bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// Android: foreground service + "Ongoing call" notification, so the
  /// microphone keeps working when the app is in the background. Started as
  /// soon as the call screen exists (the app is in the foreground then, which
  /// Android 14 requires for a microphone service), refreshed on connect.
  Future<void> _updateOngoingCallService() async {
    if (!_isAndroid || _status == IsometrikCallStatus.ended) return;
    if (!(sdk.configuration?.androidOngoingCallNotification ?? true)) return;
    _ongoingServiceRunning = true;
    await sdk.native.startOngoingCallService(
      title: peerName,
      hasVideo: hasVideo,
      connectedAt: _connectedAt,
      callId: meetingId,
    );
  }

  Future<void> _stopOngoingCallService() async {
    if (!_ongoingServiceRunning) return;
    _ongoingServiceRunning = false;
    await sdk.native.stopOngoingCallService();
  }

  // ---------------------------------------------------------------------------
  // App lifecycle: camera off in the background
  // ---------------------------------------------------------------------------

  void _onAppLifecycleChanged(AppLifecycleState state) {
    if (_status == IsometrikCallStatus.ended) return;
    switch (state) {
      case AppLifecycleState.hidden || AppLifecycleState.paused:
        // Neither OS lets a backgrounded app keep the camera: turn it off so
        // others see the camera-off tile instead of a frozen frame.
        if (_localVideoEnabled && !_cameraPausedInBackground) {
          _cameraPausedInBackground = true;
          unawaited(_syncLocalMediaState());
        }
      case AppLifecycleState.resumed:
        if (_cameraPausedInBackground) {
          _cameraPausedInBackground = false;
          unawaited(_syncLocalMediaState());
        }
        // Android lock screen: the mic prompt often cannot finish until unlock.
        if (_isAndroid &&
            _status == IsometrikCallStatus.connecting &&
            _liveKit.currentRoom == null) {
          unawaited(retryPermissionFlow());
        }
      case AppLifecycleState.inactive || AppLifecycleState.detached:
        break;
    }
  }

  /// Connect LiveKit room, call `startPublishing` API, start timer.
  /// Called when: (a) outgoing call — remote publishingStarted,
  ///              (b) incoming call — after accept API succeeds.
  Future<void> _connectAndPublish() async {
    // Group calls can see several "remote published" events and the
    // permission retry can race the first attempt: connect once.
    if (_status == IsometrikCallStatus.connected ||
        _status == IsometrikCallStatus.ended ||
        _connectInFlight) {
      return;
    }
    _connectInFlight = true;
    try {
      await _connectAndPublishOnce();
    } finally {
      _connectInFlight = false;
    }
  }

  bool _connectInFlight = false;

  Future<void> _connectAndPublishOnce() async {
    final granted = await _ensureRequiredPermissions();
    if (!granted) {
      if (defaultTargetPlatform == TargetPlatform.iOS && !isOutgoing) {
        unawaited(_iosRetryConnectWhenUnlockedOrPermissionsGranted());
      }
      return;
    }
    if (_status == IsometrikCallStatus.ended) return;

    _markConnected();
    unawaited(_updateOngoingCallService());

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
        _attachPublicSignalChannel(room);
        // CallKit can mark the call muted before tracks exist — default mic on for UX.
        _muted = false;
        notifyListeners();

        // Tell the server / remote side immediately. Audio route setup used to
        // run first and delayed REST + MQTT publishingStarted by several seconds.
        Future<void> publishFuture = Future<void>.value();
        if (!publishingAlreadyStarted) {
          publishFuture = _startPublishingWithRetry();
        }

        Future<void> audioAndMedia() async {
          await _syncLocalMediaState();
          await _syncLocalAudioState(syncNativeMute: true);
          if (defaultTargetPlatform == TargetPlatform.android) {
            await _syncAndroidVoiceAudioAfterConnect();
          } else {
            unawaited(refreshAudioRoutes());
          }
          if (isMultiParty) unawaited(fetchMeetingMembers());
          if (defaultTargetPlatform == TargetPlatform.iOS) {
            await _iosRefreshNativeVoipAudio(hardReset: hasVideo);
            await _iosHandoffAudioToLiveKit();
          }
        }

        await Future.wait([publishFuture, audioAndMedia()]);
      } catch (e) {
        IsometrikLog.e(_tag, '[$meetingId] LiveKit connect failed', e);
      }
    }
    if (_status == IsometrikCallStatus.ended) return;
  }

  /// Tells the caller the call is connected. A lock-screen Answer can race
  /// the session restore, so retry a few times before giving up.
  Future<void> _startPublishingWithRetry() async {
    for (var attempt = 0; attempt < 3; attempt++) {
      if (_status == IsometrikCallStatus.ended) return;
      try {
        final result = await sdk.startPublishing(meetingId: meetingId);
        if (result is IsometrikSuccess) return;
        IsometrikLog.w(
          _tag,
          '[$meetingId] startPublishing failed (attempt ${attempt + 1}): $result',
        );
      } catch (e) {
        IsometrikLog.w(
          _tag,
          '[$meetingId] startPublishing failed (attempt ${attempt + 1})',
          e,
        );
      }
      if (attempt < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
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
        await _setLiveKitSpeaker(_speaker);
        if (_micShouldBeOn) {
          await room.localParticipant?.setMicrophoneEnabled(true);
        }
      }
      if (hardReset && !_iosLiveKitAudioHandoffDone) {
        await _syncLocalAudioState(syncNativeMute: false);
      }
    } catch (e) {
      IsometrikLog.w(_tag, '_iosRefreshNativeVoipAudio: $e');
    }
  }

  Future<void> _iosHandoffAudioToLiveKit() async {
    if (_iosLiveKitAudioHandoffDone) return;
    try {
      await sdk.native.handoffIosVoipCallAudioToLiveKit();
      _iosLiveKitAudioHandoffDone = true;
    } catch (e) {
      IsometrikLog.w(_tag, '_iosHandoffAudioToLiveKit: $e');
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
          await _setLiveKitSpeaker(_speaker);
          if (_micShouldBeOn) {
            await room.localParticipant?.setMicrophoneEnabled(true);
          }
        } catch (e) {
          IsometrikLog.w(_tag, 'refreshIosAudioAfterAppForegrounded: $e');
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
          await local.setMicrophoneEnabled(_micShouldBeOn);
        } catch (e) {
          IsometrikLog.w(_tag, 'toggleMute error: $e');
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

  /// After an incoming ring (notification / lock screen), remote audio can stay
  /// silent until communication mode and the earpiece or speaker route are set.
  Future<void> _syncAndroidVoiceAudioAfterConnect() async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _stopTone(restoreAudioMode: false);
      final preferSpeaker = hasVideo || _speaker;
      await sdk.native.enterCallAudioMode(speaker: preferSpeaker);
      await refreshAudioRoutes();
      await _applySpeakerRoute();
    } catch (e) {
      IsometrikLog.w(_tag, '_syncAndroidVoiceAudioAfterConnect: $e');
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
    // Native first. iOS: AVAudioSession port override. Android: drops a
    // route pinned from the menu so LiveKit's speaker preference applies.
    if (defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.android) {
      try {
        await sdk.native.setSpeaker(_speaker);
      } catch (_) {}
    }
    // LiveKit caches the preference when no room is up yet.
    try {
      await _setLiveKitSpeaker(_speaker);
    } catch (e) {
      IsometrikLog.w(_tag, 'applySpeakerRoute error: $e');
    }
  }

  /// Toggle speaker / earpiece.
  Future<void> toggleSpeaker() async {
    _userAudioRoute = null;
    _speaker = !_speaker;
    _startRouteSettle();
    _audioRoutes = _withSelection(_audioRoutes, _intendedRouteId(_audioRoutes));
    notifyListeners();
    await _applySpeakerRoute();
    _safeNotify();
  }

  /// Ignores native route reports for [audioRouteSettleTime], then re-reads
  /// the route the OS settled on.
  void _startRouteSettle() {
    _routeSettleTimer?.cancel();
    _audioRoutesRefreshTimer?.cancel();
    _routeSettleTimer = Timer(
      audioRouteSettleTime,
      () => unawaited(refreshAudioRoutes()),
    );
  }

  /// Reloads [audioRoutes] from the platform.
  Future<void> refreshAudioRoutes() async {
    if (_disposed) return;
    try {
      final routes = await sdk.native.getAudioRoutes();
      if (_disposed) return;
      _setAudioRoutes(routes);
    } catch (e) {
      IsometrikLog.w(_tag, 'getAudioRoutes error: $e');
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
    if (_routeSettling) {
      // Mid-switch: keep the tick where the user put it.
      routes = _withSelection(routes, _intendedRouteId(routes));
    }
    if (listEquals(routes, _audioRoutes)) return;
    final previousIds = <String>{for (final r in _audioRoutes) r.id};
    final hadRoutes = _audioRoutes.isNotEmpty;
    _audioRoutes = routes;
    final userRoute = _userAudioRoute;
    if (userRoute != null && !routes.any((r) => r.id == userRoute.id)) {
      _userAudioRoute = null;
    }
    if (_routeSettling || !_mediaUp) {
      // Before media is up the OS reports its default route, not the call's.
      _safeNotify();
      return;
    }
    // AirPods / a headset connected mid-call take over, as on a phone call —
    // also from a forced loudspeaker or an earpiece picked from the menu.
    IsometrikAudioRoute? added;
    if (hadRoutes) {
      for (final r in routes) {
        if (r.isExternal && !previousIds.contains(r.id)) added = r;
      }
    }
    if (added != null && (_speaker || _userAudioRoute != null)) {
      unawaited(_switchAudioRoute(added));
      return;
    }
    // Keep the speaker flag in step with what is really playing.
    final selected = selectedAudioRoute;
    if (selected != null) {
      _speaker = selected.type == IsometrikAudioRouteType.speaker;
    }
    _safeNotify();
  }

  /// The route the user asked for, among [routes]: the menu pick, else the
  /// speaker, else what the OS reports off the speaker (headset / earpiece).
  String? _intendedRouteId(List<IsometrikAudioRoute> routes) {
    final user = _userAudioRoute;
    if (user != null) return user.id;
    IsometrikAudioRoute? first(bool Function(IsometrikAudioRoute) test) {
      for (final r in routes) {
        if (test(r)) return r;
      }
      return null;
    }

    if (_speaker) {
      return first((r) => r.type == IsometrikAudioRouteType.speaker)?.id;
    }
    return (first(
              (r) => r.isSelected && r.type != IsometrikAudioRouteType.speaker,
            ) ??
            first((r) => r.isExternal) ??
            first((r) => r.type == IsometrikAudioRouteType.receiver))
        ?.id;
  }

  /// [routes] with only [selectedId] ticked; unchanged when it is null.
  static List<IsometrikAudioRoute> _withSelection(
    List<IsometrikAudioRoute> routes,
    String? selectedId,
  ) {
    if (selectedId == null) return routes;
    return <IsometrikAudioRoute>[
      for (final r in routes)
        IsometrikAudioRoute(
          id: r.id,
          name: r.name,
          type: r.type,
          isSelected: r.id == selectedId,
        ),
    ];
  }

  /// Sends call audio to [route] (from [audioRoutes]).
  Future<void> selectAudioRoute(IsometrikAudioRoute route) =>
      _switchAudioRoute(route);

  Future<void> _switchAudioRoute(IsometrikAudioRoute route) async {
    _userAudioRoute = route;
    _speaker = route.type == IsometrikAudioRouteType.speaker;
    _startRouteSettle();
    // Show the tick on the new route straight away.
    _audioRoutes = _withSelection(_audioRoutes, route.id);
    _safeNotify();
    await _applyAudioRoute(route);
    _safeNotify();
  }

  /// LiveKit first (it owns the session and may re-pick a device), then the
  /// native layer pins the exact device (earpiece while AirPods are
  /// connected, one headset of two, …).
  Future<void> _applyAudioRoute(IsometrikAudioRoute route) async {
    try {
      await _setLiveKitSpeaker(route.type == IsometrikAudioRouteType.speaker);
    } catch (e) {
      IsometrikLog.w(_tag, 'setSpeakerOutputPreferred error: $e');
    }
    try {
      await sdk.native.setAudioRoute(route);
    } catch (e) {
      IsometrikLog.w(_tag, 'setAudioRoute error: $e');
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
          IsometrikLog.w(_tag, 'fetch members error: $error');
      }
    } catch (e) {
      IsometrikLog.w(_tag, 'fetch members error: $e');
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
    if (!hasVideo || _status == IsometrikCallStatus.ended || _onHold) return;

    final target = !_localVideoEnabled;
    if (target) {
      final granted = await _ensureRequiredPermissionsForVideoUpgrade();
      if (!granted) return;
    }

    _localVideoEnabled = target;
    if (target) _everHadVideo = true;
    notifyListeners();

    final local = _liveKit.currentRoom?.localParticipant;
    if (local == null || _cameraPausedInBackground) return;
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
      IsometrikLog.w(_tag, 'toggleLocalVideo error: $e');
    }
    notifyListeners();
  }

  /// Switches active camera between front and back.
  Future<void> flipCamera() async {
    if (!hasVideo ||
        !_localVideoEnabled ||
        _status == IsometrikCallStatus.ended ||
        _cameraFlipInProgress ||
        _onHold) {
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
      IsometrikLog.w(_tag, 'flipCamera error: $e');
    } finally {
      _cameraFlipInProgress = false;
      notifyListeners();
    }
  }

  /// Hang up: leave the meeting, disconnect media, end the system call UI.
  /// Completes when teardown is done.
  ///
  /// [keepMembership]: only stop publishing (`/publish/stop`), so the user
  /// stays a member and can rejoin within the booked window (scheduled
  /// calls). Same as the web SDK's `leaveCall({ keepMembership: true })`.
  Future<void> endCall({bool? keepMembership}) async {
    if (_status == IsometrikCallStatus.ended) {
      await _cleanupFuture;
      return;
    }
    // Group / public v2: stop publishing only so others stay in the room (web:
    // leaveCall({ keepMembership: true })). Full leave ends the meeting for
    // everyone on many backends when the host hangs up.
    _keepMembership =
        keepMembership ?? isGroupCall || sdk.isPublicMeeting(meetingId);
    _endWith(_defaultEndReason());
    await _cleanupFuture;
  }

  /// The camera button. On a video call it turns the camera on / off. On an
  /// audio call it follows [videoUpgradeMode]:
  /// * [IsometrikVideoUpgradeMode.direct] (and every group call) — camera on
  ///   straight away;
  /// * [IsometrikVideoUpgradeMode.requestApproval] — asks the other person
  ///   first; tapping again while waiting withdraws the request;
  /// * [IsometrikVideoUpgradeMode.disabled] — does nothing.
  Future<void> toggleCamera() async {
    if (_status == IsometrikCallStatus.ended || _onHold) return;
    if (hasVideo) return toggleLocalVideo();
    switch (videoUpgradeMode) {
      case IsometrikVideoUpgradeMode.disabled:
        return;
      case IsometrikVideoUpgradeMode.direct:
        return _enableVideo();
      case IsometrikVideoUpgradeMode.requestApproval:
        if (isMultiParty) return _enableVideo();
        if (_videoUpgradePending) return cancelVideoUpgradeRequest();
        return requestVideoUpgrade();
    }
  }

  /// Turns this audio call into a video call locally: camera on (after the
  /// camera permission) and, the first time, loudspeaker instead of earpiece.
  Future<void> _enableVideo() async {
    if (_status == IsometrikCallStatus.ended) return;
    final granted = await _ensureRequiredPermissionsForVideoUpgrade();
    if (!granted || _status == IsometrikCallStatus.ended) return;
    hasVideo = true;
    _everHadVideo = true;
    _localVideoEnabled = true;
    _safeNotify();
    await _preferSpeakerForVideo();
    await _syncLocalMediaState();
    unawaited(_updateOngoingCallService());
    _safeNotify();
  }

  /// Video calls belong on the loudspeaker — once, and only when nothing else
  /// (AirPods, headset, a route the user picked) is in use.
  Future<void> _preferSpeakerForVideo() async {
    if (_autoSpeakerForVideoDone) return;
    _autoSpeakerForVideoDone = true;
    if (_speaker || hasExternalAudioDevice || _userAudioRoute != null) return;
    _speaker = true;
    _startRouteSettle();
    _safeNotify();
    await _applySpeakerRoute();
  }

  /// Ask the other person to switch to video (WhatsApp style). Waits up to
  /// [videoUpgradeRequestTimeout]; see [isVideoUpgradePending].
  Future<void> requestVideoUpgrade() async {
    if (_publishBusy || meetingId.isEmpty || _videoUpgradePending) return;
    if (_onHold) return;
    if (_status == IsometrikCallStatus.ended) return;
    // Check the camera permission before asking the other side.
    final granted = await _ensureRequiredPermissionsForVideoUpgrade(
      restoreHasVideo: true,
    );
    if (!granted) return;
    _publishBusy = true;
    _safeNotify();
    try {
      final r = await sdk.publishVideoUpgradeRequest(meetingId: meetingId);
      if (r is IsometrikSuccess<Null>) {
        _videoUpgradePending = true;
        _videoUpgradeTimeout?.cancel();
        _videoUpgradeTimeout = Timer(videoUpgradeRequestTimeout, () {
          if (!_videoUpgradePending) return;
          unawaited(cancelVideoUpgradeRequest());
          _notice(
            const IsometrikCallNotice(
              IsometrikCallNoticeKind.videoRequestTimedOut,
            ),
          );
        });
      }
    } catch (e) {
      IsometrikLog.w(_tag, '[$meetingId] requestVideoUpgrade failed', e);
    } finally {
      _publishBusy = false;
      _safeNotify();
    }
  }

  /// Withdraw a pending [requestVideoUpgrade].
  Future<void> cancelVideoUpgradeRequest() async {
    if (!_videoUpgradePending) return;
    _clearVideoUpgradePending();
    _safeNotify();
    try {
      await sdk.publishVideoUpgradeCancelled(meetingId: meetingId);
    } catch (e) {
      IsometrikLog.w(_tag, '[$meetingId] cancel video request failed', e);
    }
  }

  void _clearVideoUpgradePending() {
    _videoUpgradePending = false;
    _videoUpgradeTimeout?.cancel();
    _videoUpgradeTimeout = null;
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
        _clearVideoUpgradePending();
        _videoUpgradeRequest = null;
        _publishBusy = false;
        await _enableVideo();
      } else {
        await sdk.publishVideoUpgradeRejected(meetingId: meetingId);
      }
      _videoUpgradeRequest = null;
    } catch (e) {
      IsometrikLog.w(_tag, 'respondToVideoUpgrade error: $e');
    } finally {
      _publishBusy = false;
      notifyListeners();
    }
  }

  /// Video upgrade is only allowed when both microphone and camera are granted.
  ///
  /// With [restoreHasVideo] the call stays audio-only afterwards (permission
  /// check before asking the other person).
  Future<bool> _ensureRequiredPermissionsForVideoUpgrade({
    bool restoreHasVideo = false,
  }) async {
    final previousHasVideo = hasVideo;
    hasVideo = true;
    final granted = await _ensureRequiredPermissions();
    if (!granted || restoreHasVideo) {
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
        hasVideo &&
            _localVideoEnabled &&
            !_cameraPausedInBackground &&
            !_onHold,
        cameraCaptureOptions: CameraCaptureOptions(
          cameraPosition: _isFrontCamera
              ? CameraPosition.front
              : CameraPosition.back,
        ),
      );
    } catch (e) {
      IsometrikLog.w(_tag, 'syncLocalMediaState error: $e');
    }
  }

  Future<void> _syncLocalAudioState({bool syncNativeMute = false}) async {
    if (_status == IsometrikCallStatus.ended) return;
    final room = _liveKit.currentRoom;
    final local = room?.localParticipant;
    if (local == null || room == null) return;
    try {
      await local.setMicrophoneEnabled(_micShouldBeOn);
      await _applySpeakerRoute();
      if (syncNativeMute) {
        await _syncNativeCallUiIndicators();
      }
    } catch (e) {
      IsometrikLog.w(_tag, 'syncLocalAudioState error: $e');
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
  // Hold
  // ---------------------------------------------------------------------------

  /// Puts the call on hold, or resumes it. See [setHold].
  Future<void> toggleHold() => setHold(!_onHold);

  /// On hold, this device stops sending its mic, camera and screen share and
  /// stops receiving everyone else's audio; the others are told (see
  /// [isParticipantOnHold]). [IsometrikCallPage] shows a hold screen instead
  /// of the video; a custom UI should do the same. Resuming restores what was on before:
  /// mute, camera and the screen share keep their own state.
  ///
  /// Only while the call is connected ([canHold]); resuming always works.
  Future<void> setHold(bool onHold) async {
    if (_holdBusy || onHold == _onHold) return;
    if (onHold && !canHold) return;
    _holdBusy = true;
    _onHold = onHold;
    if (onHold && _videoUpgradePending) {
      unawaited(cancelVideoUpgradeRequest());
    }
    _safeNotify();
    try {
      await _applyHoldMedia();
      await _publishHoldState();
    } finally {
      _holdBusy = false;
      _safeNotify();
    }
  }

  /// Pauses or restores local and remote media for [_onHold].
  Future<void> _applyHoldMedia() async {
    final room = _liveKit.currentRoom;
    final local = room?.localParticipant;
    if (room == null || local == null) return;
    try {
      await local.setMicrophoneEnabled(_micShouldBeOn);
    } catch (e) {
      IsometrikLog.w(_tag, 'hold: mic error: $e');
    }
    await _syncLocalMediaState();
    // Mute the share instead of stopping it: resuming then needs no new
    // system consent, and viewers skip muted shares meanwhile.
    for (final publication in local.videoTrackPublications) {
      if (!publication.isScreenShare) continue;
      try {
        if (_onHold) {
          await publication.mute();
        } else {
          await publication.unmute();
        }
      } catch (e) {
        IsometrikLog.w(_tag, 'hold: screen share error: $e');
      }
    }
    for (final participant in room.remoteParticipants.values) {
      for (final publication in participant.audioTrackPublications) {
        await _applyHoldToRemote(publication);
      }
    }
  }

  /// Stops (on hold) or restarts one remote participant's audio.
  ///
  /// Video is left to adaptive stream: the call page shows no remote video
  /// while on hold, so it pauses by itself; an explicit enable on resume
  /// would keep off-screen video streaming for the rest of the call.
  Future<void> _applyHoldToRemote(RemoteTrackPublication publication) async {
    if (publication.kind != TrackType.AUDIO) return;
    try {
      if (_onHold) {
        await publication.disable();
      } else {
        await publication.enable();
      }
    } catch (e) {
      IsometrikLog.w(_tag, 'hold: remote track error: $e');
    }
  }

  /// Tells everyone in the room whether this user is on hold.
  Future<void> _publishHoldState() async {
    final local = _liveKit.currentRoom?.localParticipant;
    if (local == null) return;
    try {
      await local.publishData(
        utf8.encode(jsonEncode(<String, Object>{'onHold': _onHold})),
        reliable: true,
        topic: holdDataTopic,
      );
    } catch (e) {
      IsometrikLog.w(_tag, '[$meetingId] hold state publish failed', e);
    }
  }

  /// Lets the SDK send v2-meeting call signals over this room.
  void _attachPublicSignalChannel(Room room) {
    sdk.attachPublicSignalChannel(meetingId, (payload) async {
      final local = room.localParticipant;
      if (local == null) throw StateError('No local participant');
      await local.publishData(
        payload,
        reliable: true,
        topic: IsometrikCallSdk.publicCallControlTopic,
      );
    });
  }

  void _onDataReceived(DataReceivedEvent e) {
    if (e.topic == IsometrikCallSdk.publicCallControlTopic) {
      sdk.handlePublicSignal(
        e.data,
        participantIdentity: e.participant?.identity,
      );
      return;
    }
    if (e.topic != holdDataTopic) return;
    final identity = e.participant?.identity;
    if (identity == null) return;
    bool? onHold;
    try {
      final decoded = jsonDecode(utf8.decode(e.data));
      if (decoded is Map && decoded['onHold'] is bool) {
        onHold = decoded['onHold'] as bool;
      }
    } catch (_) {}
    if (onHold == null) return;
    final changed = onHold
        ? _remoteHeld.add(identity)
        : _remoteHeld.remove(identity);
    if (changed) _safeNotify();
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
    if (enabled && _onHold) return 'Resume the call to share your screen.';
    _screenShareBusy = true;
    _safeNotify();
    try {
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        return await _setIosScreenShare(enabled, local);
      }
      return await _setAndroidScreenShare(enabled, local);
    } catch (e) {
      IsometrikLog.w(_tag, 'setScreenShareEnabled($enabled): $e');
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
      IsometrikLog.w(_tag, 'stopScreenCaptureService: $e');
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
      IsometrikLog.w(_tag, 'stop share on takeover: $e');
    } finally {
      _screenShareBusy = false;
      _safeNotify();
    }
  }

  /// Rebuild the call UI as soon as tracks change instead of waiting for the
  /// 1s timer tick, and keep remote screen shares at full quality.
  /// The media room whose events this controller follows.
  Room? _boundRoom;

  /// Tests: follow [room]'s events as if media had just connected.
  @visibleForTesting
  void debugAttachRoom(Room room) {
    if (_status != IsometrikCallStatus.connected) _markConnected();
    _bindRoomListener(room);
  }

  void _bindRoomListener(Room room) {
    unawaited(_roomListener?.dispose());
    _boundRoom = room;
    final listener = room.createListener();
    _roomListener = listener;
    listener
      ..on<TrackSubscribedEvent>((e) {
        // On hold: media that arrives now stays paused too.
        if (_onHold) unawaited(_applyHoldToRemote(e.publication));
        if (e.track is AudioTrack) {
          if (defaultTargetPlatform == TargetPlatform.android) {
            // Remote audio can stay silent until communication mode is set.
            unawaited(_syncAndroidVoiceAudioAfterConnect());
          } else if (defaultTargetPlatform == TargetPlatform.iOS) {
            unawaited(_iosHandoffAudioToLiveKit());
            unawaited(_iosRefreshNativeVoipAudio(hardReset: false));
          }
        }
        if (e.track is VideoTrack && !e.publication.isScreenShare) {
          _everHadVideo = true;
          unawaited(_preferSpeakerForVideo());
        }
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
      ..on<DataReceivedEvent>(_onDataReceived)
      ..on<RoomReconnectingEvent>((_) => _setSelfReconnecting(true))
      ..on<RoomReconnectedEvent>((_) => _setSelfReconnecting(false))
      ..on<RoomDisconnectedEvent>((e) {
        // Our own leave disposes this listener first, so this is the room
        // going away under us: LiveKit gave up reconnecting, or the server
        // closed it.
        if (e.reason == DisconnectReason.clientInitiated) return;
        IsometrikLog.w(_tag, '[$meetingId] media room closed: ${e.reason}');
        final wasConnected = _connectedAt != null;
        _endWith(
          wasConnected
              ? IsometrikCallEndReason.completed
              : IsometrikCallEndReason.failed,
          native: IsometrikNativeEndReason.failed,
          tone: wasConnected ? IsometrikCallTone.ended : null,
        );
      })
      ..on<ParticipantConnectedEvent>((e) {
        _disarmPeerWatchdog();
        // Someone who joins late learns that this user is on hold.
        if (_onHold) unawaited(_publishHoldState());
        // A third person: this stays a group call after they leave.
        if (room.remoteParticipants.length > 1) _markOthersInvited();
        if (isMultiParty) {
          _notice(
            IsometrikCallNotice(
              IsometrikCallNoticeKind.participantJoined,
              participantIdentity: e.participant.identity,
              participantName: e.participant.name,
            ),
          );
        }
        _scheduleMembersRefetch();
        _safeNotify();
      })
      ..on<ParticipantDisconnectedEvent>((e) {
        _screenShareStartedAt.remove(e.participant.identity);
        _remoteHeld.remove(e.participant.identity);
        if (room.remoteParticipants.isEmpty) _armPeerWatchdog(dropped: true);
        if (isMultiParty) {
          _notice(
            IsometrikCallNotice(
              IsometrikCallNoticeKind.participantLeft,
              participantIdentity: e.participant.identity,
              participantName: e.participant.name,
            ),
          );
        }
        _scheduleMembersRefetch();
        _safeNotify();
      });
    _seedScreenShares(room);
    // 1:1: the other person may never arrive (their app died after the
    // answer). Same timeout, shown as connecting rather than reconnecting.
    if (room.remoteParticipants.isEmpty) _armPeerWatchdog(dropped: false);
  }

  /// Single teardown path for LiveKit media + screen-share resources.
  Future<void> _disconnectMedia() async {
    sdk.detachPublicSignalChannel(meetingId);
    final listener = _roomListener;
    _roomListener = null;
    _boundRoom = null;
    await listener?.dispose();
    _screenShareStartedAt.clear();
    _remoteHeld.clear();
    _onHold = false;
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

  /// LiveKit's speaker preference (replaces the deprecated `Room.setSpeakerOn`).
  ///
  /// The loudspeaker is always *forced*: unforced, LiveKit lets a connected
  /// headset win and, on iOS, clears our `.speaker` port override on every
  /// engine event — the user could then never pick the speaker.
  static Future<void> _setLiveKitSpeaker(bool on) =>
      debugSetSpeakerOutputPreferred(on, on);

  static Future<void> _setLiveKitSpeakerOutput(bool preferred, bool force) {
    final audio = AudioManager.instance;
    // Android: every call makes LiveKit's AudioSwitch re-pick a device, which
    // would undo an exact pick (earpiece with AirPods on). iOS re-applies on
    // purpose (foreground / refresh paths re-assert the route).
    if (defaultTargetPlatform == TargetPlatform.android &&
        audio.isSpeakerOutputPreferred == preferred &&
        audio.isSpeakerOutputForced == (preferred && force)) {
      return Future<void>.value();
    }
    return audio.setSpeakerOutputPreferred(preferred, force: force);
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
      case IsometrikFailure(:final error):
        IsometrikLog.w(_tag, '[$meetingId] accept failed', error);
        // Tell the server, so the caller stops ringing.
        unawaited(sdk.rejectCallOnce(meetingId).catchError((Object _) {}));
        _endWith(
          IsometrikCallEndReason.failed,
          native: IsometrikNativeEndReason.failed,
          skipLeave: true,
        );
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
    _tick?.cancel();
    _peerWatchdog?.cancel();
    _clearVideoUpgradePending();
    _lifecycleListener?.dispose();
    _lifecycleListener = null;
    unawaited(_notices.close());
    unawaited(_stopTone(restoreAudioMode: _connectedAt == null));
    unawaited(_stopOngoingCallService());
    _audioRoutesRefreshTimer?.cancel();
    _routeSettleTimer?.cancel();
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
    _stateChanges.dispose();
    _callDuration.dispose();
  }
}

/// [ChangeNotifier] the controller can fire from outside the class.
class _StateNotifier extends ChangeNotifier {
  void notify() => notifyListeners();
}
