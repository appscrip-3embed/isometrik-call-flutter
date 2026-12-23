import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:livekit_client/livekit_client.dart';

import '../api/isometrik_api_error.dart';
import '../models/models.dart';
import '../utils/isometrik_log.dart';
import 'initials.dart';
import 'isometrik_call_controller.dart';
import 'isometrik_call_theme.dart';
import 'participant_grid.dart';

part 'add_people_sheet.dart';
part 'audio_route_menu.dart';
part 'call_controls_bar.dart';
part 'more_options_menu.dart';
part 'participants_sheet.dart';

const Size _kMinimizedWindowSize = Size(124, 176);

/// Configuration for customising the SDK's default [IsometrikCallPage].
///
/// Every property is optional — sensible defaults are applied.  Host apps
/// can override individual sections (header, avatar, controls) via builder
/// callbacks while keeping the rest of the default UI.
class IsometrikCallPageConfig {
  const IsometrikCallPageConfig({
    this.theme,
    this.strings,
    this.backgroundColor = Colors.black,
    @Deprecated(
      'Not shown: the SDK cannot guarantee end-to-end encryption. '
      'Use headerBuilder for your own label.',
    )
    this.showEncryptionLabel = false,
    @Deprecated('Not shown. Use headerBuilder for your own label.')
    this.encryptionLabelText = 'End-to-end encrypted',
    this.showVideoUpgradeButton = true,
    this.showScreenShareButton = true,
    this.showHoldButton = true,
    this.allowScreenShareZoom = true,
    this.screenShareMaxZoom = 4.0,
    this.localDisplayName,
    this.localAvatarUrl,
    this.cameraOffBackgroundColor,
    this.cameraOffAccentColor,
    @Deprecated('Not shown. Log IsometrikCallController.meetingId instead.')
    this.showMeetingIdDebug = false,
    this.autoPopOnEnded = true,
    this.autoPopDelay = const Duration(seconds: 2),
    this.headerBuilder,
    this.avatarBuilder,
    this.controlsBuilder,
    this.videoUpgradeRequestBuilder,
    this.statusTextStyle,
    this.peerNameTextStyle,
    this.onCallEnded,
    this.canRevealIncomingBlur,
    this.unblurButtonText = 'Unblur',
    this.unblurButtonBackgroundColor,
    this.unblurButtonForegroundColor,
    this.participantResolver,
    this.resolveImageUrl,
    this.allowAddParticipants = false,
    this.showAudioRoutePicker = true,
    this.minimizeWhenHidden = true,
  });

  /// Colors, font, shapes. Defaults to [IsometrikCallTheme] (dark).
  final IsometrikCallTheme? theme;

  /// Every label on the call screen. Defaults to [IsometrikCallStrings]
  /// (English).
  final IsometrikCallStrings? strings;

  /// Behind the call content while it loads.
  final Color backgroundColor;

  final bool showEncryptionLabel;
  final String encryptionLabelText;

  /// Show the camera button on audio calls. What it does follows
  /// `IsometrikCallConfiguration.videoUpgradeMode` (ask first / turn on
  /// straight away); it is never shown when that mode is `disabled`.
  final bool showVideoUpgradeButton;

  /// Show the screen-share button in the default control bar (Android / iOS).
  ///
  /// iOS also needs a Broadcast Upload Extension in the host app — see
  /// INTEGRATION.md "Screen sharing".
  final bool showScreenShareButton;

  /// Show "Hold call" in the More (⋯) menu of the default control bar. On
  /// hold, this user's mic, camera and screen share pause, they hear nobody,
  /// and the others see "‹name› put you on hold". See
  /// [IsometrikCallController.setHold].
  final bool showHoldButton;

  /// Let viewers pinch, drag and double-tap to zoom into a remote participant's
  /// shared screen.
  final bool allowScreenShareZoom;

  /// Largest zoom on a shared screen (1 = fit to view). Values below 1 are
  /// treated as 1.
  final double screenShareMaxZoom;

  /// This user's name / photo for their own tile while their camera is off.
  /// Defaults to "You" with an initial.
  final String? localDisplayName;
  final String? localAvatarUrl;

  /// Camera-off tile background. Defaults to the app theme: near-black in
  /// dark mode, light grey in light mode.
  final Color? cameraOffBackgroundColor;

  /// Camera-off tile name + speaking indicator color. Defaults to the
  /// theme's `colorScheme.primary`.
  final Color? cameraOffAccentColor;

  final bool showMeetingIdDebug;

  /// Auto-pop this route after the call ends.
  final bool autoPopOnEnded;
  final Duration autoPopDelay;

  /// Replace the title / status block at the top of the screen. Read the
  /// theme with [IsometrikCallThemeScope.of]; bind a timer to
  /// [IsometrikCallController.callDuration].
  final Widget Function(BuildContext context, IsometrikCallController ctrl)?
  headerBuilder;

  /// Replace the big avatar of 1:1 audio calls.
  final Widget Function(BuildContext context, IsometrikCallController ctrl)?
  avatarBuilder;

  /// Replace the default control buttons (mute / speaker / end).
  final Widget Function(BuildContext context, IsometrikCallController ctrl)?
  controlsBuilder;

  /// Replace the "peer wants to switch to video" prompt shown on an audio
  /// call when the other side requests video.
  ///
  /// [request] carries the requester (`senderName`, `senderId`, …). Wire the
  /// buttons to [onAccept] / [onDecline] — they send the response and log
  /// failures. Disable them while `ctrl.isPublishBusy` is true.
  ///
  /// The returned widget is laid over the whole call screen, so position it
  /// yourself (e.g. wrap in [Center]). When null, the default card is shown.
  final Widget Function(
    BuildContext context,
    IsometrikCallController ctrl,
    IsometrikMeeting request,
    VoidCallback onAccept,
    VoidCallback onDecline,
  )?
  videoUpgradeRequestBuilder;

  /// Merged over [IsometrikCallTheme.statusStyle] for "Calling…" / timer.
  final TextStyle? statusTextStyle;

  /// Merged over [IsometrikCallTheme.titleStyle] for the call title.
  final TextStyle? peerNameTextStyle;

  IsometrikCallTheme get resolvedTheme => theme ?? const IsometrikCallTheme();
  IsometrikCallStrings get resolvedStrings =>
      strings ?? const IsometrikCallStrings();

  /// Fires after the call ends (and after auto-pop if enabled).
  final VoidCallback? onCallEnded;

  /// Gate for the in-call blur reveal action.
  ///
  /// Return `true` for subscribed/allowed users; return `false` to keep blur.
  /// If omitted, reveal is allowed.
  final bool Function(IsometrikCallController ctrl)? canRevealIncomingBlur;

  /// Label for the blur reveal button.
  final String unblurButtonText;

  /// Optional background color for the unblur button.
  final Color? unblurButtonBackgroundColor;

  /// Optional foreground color for the unblur button text/icon.
  final Color? unblurButtonForegroundColor;

  /// Name / photo for a remote participant, looked up by their user id (the
  /// LiveKit participant identity). Return null to fall back to the meeting
  /// `members` payload, then to the LiveKit display name.
  final IsometrikParticipantProfile? Function(String userId)?
  participantResolver;

  /// Turns a raw image value (e.g. a storage object key from the meeting
  /// payload) into a loadable URL. Return null when there is no image.
  final String? Function(String raw)? resolveImageUrl;

  /// Let users add people mid-call. Off by default — opt in per app.
  ///
  /// When on, the top-right button opens "Add people" on a 1:1 call, and the
  /// participants sheet on a group call shows an "Add people" row. When off,
  /// 1:1 calls have no top-right button and group calls still get the
  /// participants sheet (view only).
  final bool allowAddParticipants;

  /// When AirPods / a headset / car audio is connected, the audio button
  /// opens an output picker instead of toggling the speaker.
  final bool showAudioRoutePicker;

  /// Keep a live call on screen when the app navigates away from it.
  ///
  /// When another full-screen route covers the call page (e.g. the user taps
  /// a chat notification and the app opens the chat), or the app's
  /// navigation removes it (`pushAndRemoveUntil`, `pushReplacement`,
  /// go_router `go`, …), the call switches to the floating window, as the
  /// minimize button does. Tap the window to return to the call.
  ///
  /// Not while the SDK's in-app incoming screen covers the call (call
  /// waiting). Turn off only if your app shows its own "return to call" UI.
  final bool minimizeWhenHidden;
}

/// A remote participant's display name and photo, as given by
/// [IsometrikCallPageConfig.participantResolver].
class IsometrikParticipantProfile {
  const IsometrikParticipantProfile({required this.name, this.imageUrl});

  final String name;
  final String? imageUrl;
}

/// Default in-call screen provided by the SDK.
///
/// Displays call status (calling → ringing → connected with timer → ended),
/// audio controls (mute, speaker, end), and video upgrade negotiation.
///
/// Mirrors Swift `ISMLiveCallView.swift` + `ISMCallControlsView.swift`.
///
/// **Quick start:**
/// ```dart
/// final controller = await sdk.startCall(
///   memberId: userId,
///   memberName: 'Alice',
/// );
/// if (controller != null) {
///   IsometrikCallPage.show(context, controller: controller);
/// }
/// ```
class IsometrikCallPage extends StatefulWidget {
  const IsometrikCallPage({
    super.key,
    required this.controller,
    this.config = const IsometrikCallPageConfig(),
  });

  final IsometrikCallController controller;
  final IsometrikCallPageConfig config;

  /// Convenience method to push the call page onto the navigator.
  static Future<void> show(
    BuildContext context, {
    required IsometrikCallController controller,
    IsometrikCallPageConfig config = const IsometrikCallPageConfig(),
    bool animateFromMinimized = false,
    Offset? minimizedOffset,
    bool useRootNavigator = true,
  }) {
    return Navigator.of(context, rootNavigator: useRootNavigator).push<void>(
      PageRouteBuilder<void>(
        opaque: true,
        transitionDuration: const Duration(milliseconds: 280),
        reverseTransitionDuration: const Duration(milliseconds: 240),
        pageBuilder: (_, _, _) =>
            IsometrikCallPage(controller: controller, config: config),
        transitionsBuilder:
            (
              BuildContext routeContext,
              Animation<double> animation,
              Animation<double> secondaryAnimation,
              Widget child,
            ) {
              final viewport = MediaQuery.sizeOf(routeContext);
              final fullRect = Offset.zero & viewport;
              final pipOffset =
                  minimizedOffset ?? controller.minimizedWindowOffset;
              final pipRect = Rect.fromLTWH(
                pipOffset.dx,
                pipOffset.dy,
                _kMinimizedWindowSize.width,
                _kMinimizedWindowSize.height,
              );

              final curved = CurvedAnimation(
                parent: animation,
                curve: Curves.easeOutCubic,
                reverseCurve: Curves.easeInCubic,
              );
              final isReversing = animation.status == AnimationStatus.reverse;
              final fromRect = isReversing
                  ? fullRect
                  : (animateFromMinimized ? pipRect : fullRect);
              final toRect = isReversing && controller.isMinimized
                  ? pipRect
                  : fullRect;
              final rect =
                  Rect.lerp(fromRect, toRect, curved.value) ?? fullRect;
              final rounded =
                  (animateFromMinimized && !isReversing) ||
                  (isReversing && controller.isMinimized);
              final radius = BorderRadius.circular(
                rounded ? 14 * (1 - curved.value) : 0,
              );

              if (rect == fullRect && radius == BorderRadius.zero) {
                return child;
              }
              return Stack(
                children: <Widget>[
                  Positioned.fromRect(
                    rect: rect,
                    child: ClipRRect(borderRadius: radius, child: child),
                  ),
                ],
              );
            },
      ),
    );
  }

  @override
  State<IsometrikCallPage> createState() => _IsometrikCallPageState();
}

class _IsometrikCallPageState extends State<IsometrikCallPage>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  bool _endedPopScheduled = false;

  // Zoom on a remote screen share.
  final TransformationController _shareZoom = TransformationController();
  late final AnimationController _shareZoomAnim;
  Animation<Matrix4>? _shareZoomTween;
  Offset? _shareDoubleTapPos;
  String? _shareZoomTrackSid;

  /// Zoom level shown in the chip, rounded to 0.1 (1.0 = not zoomed). Only
  /// this is in page state, so pinching does not rebuild the page every frame.
  double _shareZoomLevel = 1;

  /// Participant strip under a shared screen is hidden (handle toggles it).
  bool _shareStripCollapsed = false;
  bool _allowNextPop = false;
  bool _showLocalInFullscreen = false;
  Offset? _pipOffset;
  bool _isDraggingPip = false;
  Size? _lastPipCanvasSize;
  _PipCorner _pipCorner = _PipCorner.bottomRight;
  bool _incomingBlurRevealed = false;
  final GlobalKey _audioButtonKey = GlobalKey();
  final GlobalKey _moreButtonKey = GlobalKey();

  static const Size _pipSize = Size(122, 178);
  static const EdgeInsets _pipEdgePadding = EdgeInsets.fromLTRB(
    18,
    96,
    18,
    156,
  );

  IsometrikCallController get _ctrl => widget.controller;
  IsometrikCallPageConfig get _cfg => widget.config;
  IsometrikCallTheme get _theme => _cfg.resolvedTheme;
  IsometrikCallStrings get _str => _cfg.resolvedStrings;

  StreamSubscription<IsometrikCallNotice>? _noticeSub;
  String? _noticeText;
  Timer? _noticeTimer;

  /// False while another opaque route fully covers this page.
  ValueListenable<bool>? _tickerMode;

  /// Kept for [dispose], where the tree can no longer be looked up: the
  /// floating window goes into this navigator's overlay.
  NavigatorState? _rootNavigator;

  /// 1:1 with a single remote: label that tile with the host-provided peer.
  /// Never in a group call — there [IsometrikCallController.peerName] is the
  /// group, not the person on the tile.
  bool _usesPeerForSingleRemote(int remoteCount) =>
      !_ctrl.isMultiParty &&
      remoteCount <= 1 &&
      _ctrl.peerName.trim().isNotEmpty;

  IsometrikParticipantProfile _profileFor(
    RemoteParticipant participant,
    int fallbackIndex,
  ) => _resolveRemoteParticipant(
    participant,
    ctrl: _ctrl,
    cfg: _cfg,
    fallbackIndex: fallbackIndex,
  );

  bool get _isIncomingBlurEnabled => _ctrl.shouldBlurIncomingCallByDefault;
  bool get _showIncomingBlur =>
      _isIncomingBlurEnabled && !_incomingBlurRevealed;
  bool get _canRevealIncomingBlur =>
      _cfg.canRevealIncomingBlur?.call(_ctrl) ?? true;

  VideoTrack? _localPreviewTrack;

  /// Camera preview while a video call is still dialling. Never on audio
  /// calls: the camera must not turn on unless the user asked for video.
  Future<void> initLocalCamera() async {
    if (!_ctrl.hasVideo || !_ctrl.isLocalVideoEnabled) return;
    // Only create a preview track if not yet connected to a LiveKit room.
    if (_ctrl.liveKit.currentRoom != null || _localPreviewTrack != null) {
      return;
    }
    final LocalVideoTrack track;
    try {
      track = await LocalVideoTrack.createCameraTrack();
    } catch (e) {
      // No camera permission yet / camera busy: the call works without it.
      IsometrikLog.w('CallPage', 'camera preview unavailable', e);
      return;
    }
    if (!mounted || _ctrl.liveKit.currentRoom != null) {
      // Page was disposed before async gap finished — clean up immediately.
      try {
        await track.stop();
      } catch (_) {}
      return;
    }
    _localPreviewTrack = track;
    setState(() {});
  }

  void _runAction(Future<void> Function() action, {String? label}) {
    unawaited(
      action().catchError((Object error, StackTrace stackTrace) {
        IsometrikLog.w(
          'CallPage',
          'action${label != null ? ' [$label]' : ''} failed',
          error,
        );
      }),
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _IsometrikCallViewRegistry.markVisible(_ctrl.meetingId);
    _ctrl.stateChanges.addListener(_onControllerChanged);
    _shareZoom.addListener(_onShareZoomChanged);
    _shareZoomAnim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    )..addListener(_onShareZoomTick);
    _noticeSub = _ctrl.notices.listen(_onNotice);
    unawaited(_requestPermissionsOnPageOpen().then((_) => initLocalCamera()));
    // CallKit end while app was backgrounded can open this route already in `ended` state.
    if (_ctrl.status == IsometrikCallStatus.ended) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _scheduleAutoPopIfEnded();
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _rootNavigator =
        Navigator.maybeOf(context, rootNavigator: true) ??
        Navigator.maybeOf(context);
    // getValuesNotifier replaces this only from Flutter 3.35; the package
    // still supports older Flutter.
    // ignore: deprecated_member_use
    final tickerMode = TickerMode.getNotifier(context);
    if (!identical(tickerMode, _tickerMode)) {
      _tickerMode?.removeListener(_onTickerModeChanged);
      _tickerMode = tickerMode..addListener(_onTickerModeChanged);
    }
  }

  /// The call still needs a screen: not ended, not already minimized.
  bool get _callNeedsScreen =>
      _cfg.minimizeWhenHidden &&
      !_ctrl.isMinimized &&
      _ctrl.status != IsometrikCallStatus.ended;

  void _onTickerModeChanged() {
    if (_tickerMode?.value ?? true) return;
    // Fires while the overlay rebuilds; change routes after the frame.
    WidgetsBinding.instance.addPostFrameCallback((_) => _minimizeIfCovered());
  }

  /// Another full-screen route now covers this page (e.g. the app opened a
  /// chat from a notification). Move the call to the floating window, and
  /// drop this hidden route: tapping the window opens the call on top.
  void _minimizeIfCovered() {
    if (!mounted || (_tickerMode?.value ?? true) || !_callNeedsScreen) return;
    // Call waiting: the SDK's own incoming screen is on top of this call.
    if (_ctrl.sdk.inAppIncomingCall.value != null) return;
    final route = ModalRoute.of(context);
    final navigator = route?.navigator;
    if (route == null || navigator == null) return;
    if (!route.isActive || route.isCurrent) return;
    IsometrikLog.d('CallPage', 'call page covered; showing floating window');
    unawaited(_disposeLocalPreviewTrack());
    _ctrl.setMinimized(true);
    _IsometrikMinimizedCallOverlay.show(
      context: _rootNavigator?.context ?? context,
      controller: _ctrl,
      config: _cfg,
    );
    navigator.removeRoute(route);
  }

  /// The app's navigation removed this page while the call is live: show the
  /// floating window so the call is not left without any UI.
  void _minimizeIfRemoved() {
    if (!_callNeedsScreen) return;
    final navigator = _rootNavigator;
    if (navigator == null) return;
    final ctrl = _ctrl;
    final cfg = _cfg;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!navigator.mounted) return;
      if (ctrl.isMinimized || ctrl.status == IsometrikCallStatus.ended) return;
      // Another call page for this call is on screen (e.g. pushReplacement).
      if (_IsometrikCallViewRegistry.isVisible(ctrl.meetingId)) return;
      IsometrikLog.d('CallPage', 'call page removed; showing floating window');
      ctrl.setMinimized(true);
      _IsometrikMinimizedCallOverlay.show(
        context: navigator.context,
        controller: ctrl,
        config: cfg,
      );
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void didUpdateWidget(covariant IsometrikCallPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller.meetingId != widget.controller.meetingId) {
      _incomingBlurRevealed = false;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _IsometrikCallViewRegistry.markHidden(_ctrl.meetingId);
    _tickerMode?.removeListener(_onTickerModeChanged);
    _minimizeIfRemoved();
    _ctrl.stateChanges.removeListener(_onControllerChanged);
    unawaited(_noticeSub?.cancel());
    _noticeTimer?.cancel();
    _disposeLocalPreviewTrack();
    _shareZoomAnim.dispose();
    _shareZoom.dispose();
    super.dispose();
  }

  void _onNotice(IsometrikCallNotice notice) {
    if (!mounted) return;
    final s = _str;
    final name = _noticeName(notice);
    final text = switch (notice.kind) {
      IsometrikCallNoticeKind.videoRequestDeclined => s.videoRequestDeclined,
      IsometrikCallNoticeKind.videoRequestTimedOut => s.videoRequestTimedOut,
      IsometrikCallNoticeKind.participantJoined => s.participantJoined(name),
      IsometrikCallNoticeKind.participantLeft => s.participantLeft(name),
      IsometrikCallNoticeKind.inviteeDeclined => s.inviteeDeclined(name),
    };
    setState(() => _noticeText = text);
    _noticeTimer?.cancel();
    _noticeTimer = Timer(const Duration(milliseconds: 2800), () {
      if (mounted) setState(() => _noticeText = null);
    });
  }

  String _noticeName(IsometrikCallNotice notice) {
    final id = notice.participantIdentity?.trim() ?? '';
    return _resolveProfileByIdentity(
      id,
      ctrl: _ctrl,
      cfg: _cfg,
      fallbackName: () {
        final raw = notice.participantName?.trim() ?? '';
        return raw.isNotEmpty && !_MinimizedCallWindowState._looksLikeId(raw)
            ? raw
            : _str.participantFallbackName(1);
      },
    ).name;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed) {
      _runAction(
        _ctrl.refreshIosAudioAfterAppForegrounded,
        label: 'ios_audio_foreground',
      );
    }
  }

  Future<void> _disposeLocalPreviewTrack() async {
    final track = _localPreviewTrack;
    if (track == null) return;
    _localPreviewTrack = null;
    try {
      await track.stop();
    } catch (_) {}
  }

  void _onControllerChanged() {
    if (!mounted) return;

    // Once the LiveKit room is established, the standalone preview track is
    // no longer needed. Release it so the camera is not captured twice.
    if (_localPreviewTrack != null &&
        (_ctrl.liveKit.currentRoom != null || !_ctrl.isLocalVideoEnabled)) {
      _disposeLocalPreviewTrack();
    }

    final shareSid = _ctrl.remoteScreenShare?.track.sid;
    if (shareSid != null) _syncShareZoomTrack(shareSid);

    setState(() {});

    if (_ctrl.status == IsometrikCallStatus.ended) {
      _scheduleAutoPopIfEnded();
    }
  }

  void _scheduleAutoPopIfEnded() {
    if (_ctrl.status != IsometrikCallStatus.ended) return;
    if (!_cfg.autoPopOnEnded || _endedPopScheduled) return;
    _endedPopScheduled = true;
    _IsometrikMinimizedCallOverlay.dismiss(_ctrl.meetingId);
    Future<void>.delayed(_cfg.autoPopDelay, () {
      if (mounted) {
        _cfg.onCallEnded?.call();
        Navigator.of(context).maybePop();
      }
    });
  }

  Future<void> _requestPermissionsOnPageOpen() async {
    // Keeps backward compatibility for hosts that rely on page-level preflight.
    await _ctrl.preflightPermissionsIfNeeded();
  }

  Future<bool> _onBackPressed() async {
    if (_allowNextPop) return true;
    if (_ctrl.status == IsometrikCallStatus.ended) return true;
    await _minimizeCallView();
    // Never pop an active call route on back — that disconnects media. If
    // minimize failed, keep the user on the in-call screen.
    return false;
  }

  /// [PopScope] cannot await in [PopScope.onPopInvokedWithResult]; this mirrors
  /// the old navigator pop-veto flow by popping when [_onBackPressed] allows it.
  Future<void> _completeSystemPopIfAllowed(dynamic result) async {
    if (!mounted) return;
    final allowPop = await _onBackPressed();
    if (!mounted) return;
    if (allowPop) {
      Navigator.of(context).pop(result);
    }
  }

  void _swapVideoTiles() {
    setState(() {
      _showLocalInFullscreen = !_showLocalInFullscreen;
    });
  }

  Rect _pipBounds(Size canvasSize) {
    final left = _pipEdgePadding.left;
    final top = _pipEdgePadding.top;
    final right = math.max(
      left,
      canvasSize.width - _pipSize.width - _pipEdgePadding.right,
    );
    final bottom = math.max(
      top,
      canvasSize.height - _pipSize.height - _pipEdgePadding.bottom,
    );
    return Rect.fromLTRB(left, top, right, bottom);
  }

  Offset _clampPipOffset(Offset offset, Size canvasSize) {
    final bounds = _pipBounds(canvasSize);
    return Offset(
      offset.dx.clamp(bounds.left, bounds.right).toDouble(),
      offset.dy.clamp(bounds.top, bounds.bottom).toDouble(),
    );
  }

  Offset _snapToNearestCorner(Offset current, Size canvasSize) {
    final bounds = _pipBounds(canvasSize);
    final corners = <Offset>[
      Offset(bounds.left, bounds.top),
      Offset(bounds.right, bounds.top),
      Offset(bounds.left, bounds.bottom),
      Offset(bounds.right, bounds.bottom),
    ];
    var nearest = corners.first;
    var bestDistance = double.infinity;
    for (final corner in corners) {
      final dx = current.dx - corner.dx;
      final dy = current.dy - corner.dy;
      final dist = dx * dx + dy * dy;
      if (dist < bestDistance) {
        bestDistance = dist;
        nearest = corner;
      }
    }
    return nearest;
  }

  _PipCorner _cornerForOffset(Offset current, Size canvasSize) {
    final bounds = _pipBounds(canvasSize);
    final corners = <(_PipCorner, Offset)>[
      (_PipCorner.topLeft, Offset(bounds.left, bounds.top)),
      (_PipCorner.topRight, Offset(bounds.right, bounds.top)),
      (_PipCorner.bottomLeft, Offset(bounds.left, bounds.bottom)),
      (_PipCorner.bottomRight, Offset(bounds.right, bounds.bottom)),
    ];
    var nearest = corners.first.$1;
    var bestDistance = double.infinity;
    for (final corner in corners) {
      final dx = current.dx - corner.$2.dx;
      final dy = current.dy - corner.$2.dy;
      final dist = dx * dx + dy * dy;
      if (dist < bestDistance) {
        bestDistance = dist;
        nearest = corner.$1;
      }
    }
    return nearest;
  }

  Offset _offsetForCorner(_PipCorner corner, Size canvasSize) {
    final bounds = _pipBounds(canvasSize);
    return switch (corner) {
      _PipCorner.topLeft => Offset(bounds.left, bounds.top),
      _PipCorner.topRight => Offset(bounds.right, bounds.top),
      _PipCorner.bottomLeft => Offset(bounds.left, bounds.bottom),
      _PipCorner.bottomRight => Offset(bounds.right, bounds.bottom),
    };
  }

  Future<bool> _minimizeCallView() async {
    if (_ctrl.isMinimized) return true;

    // Stop the local preview track before minimizing so the camera hardware
    // is fully released. The minimized overlay renders from the LiveKit room
    // track, which is managed by the controller — not this standalone preview.
    await _disposeLocalPreviewTrack();
    if (!mounted) return false;

    _ctrl.setMinimized(true);
    final popped = await _popCallRoute();
    if (!mounted) return popped;
    if (!popped) {
      _ctrl.setMinimized(false);
    } else {
      if (!context.mounted) return popped;
      final overlayAnchorContext =
          Navigator.maybeOf(context, rootNavigator: true)?.context ?? context;
      if (!overlayAnchorContext.mounted) return popped;
      _IsometrikMinimizedCallOverlay.show(
        context: overlayAnchorContext,
        controller: _ctrl,
        config: _cfg,
      );
    }
    return popped;
  }

  Future<bool> _popCallRoute() async {
    final pageNavigator = Navigator.maybeOf(context);
    if (pageNavigator != null) {
      _allowNextPop = true;
      final didPop = await pageNavigator.maybePop();
      _allowNextPop = false;
      if (didPop) return true;
    }

    if (!mounted) return false;

    final rootNavigator = Navigator.maybeOf(context, rootNavigator: true);
    if (rootNavigator != null && !identical(rootNavigator, pageNavigator)) {
      _allowNextPop = true;
      final didPop = await rootNavigator.maybePop();
      _allowNextPop = false;
      if (didPop) return true;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: IsometrikCallThemeScope.wrap(
        theme: _theme,
        strings: _str,
        child: Builder(builder: _buildPage),
      ),
    );
  }

  Widget _buildPage(BuildContext context) {
    final theme = _theme;
    final videoReq = _ctrl.videoUpgradeRequest;
    final isEnded = _ctrl.status == IsometrikCallStatus.ended;
    final permissionBlocked = _ctrl.hasMissingPermissions;
    final remoteShare = _ctrl.remoteScreenShare;
    final remoteCount =
        _ctrl.liveKit.currentRoom?.remoteParticipants.length ?? 0;
    // On hold: no remote video on screen (adaptive stream then pauses it).
    final onHold = _ctrl.isOnHold && !isEnded;
    // Video layout as soon as anyone has a camera on — including the other
    // side of an audio call that turned theirs on.
    final showVideoLayout =
        !onHold &&
        (_ctrl.hasVideo || remoteShare != null || _ctrl.hasAnyVideoStreaming);
    // Group calls (audio or video) share one tile grid once someone joined.
    final showGrid =
        !onHold && remoteShare == null && _ctrl.isMultiParty && remoteCount > 0;
    // 1:1: the other person put this call on hold.
    final peerOnHold = !onHold && !_ctrl.isMultiParty && _ctrl.isRemoteOnHold;
    final showLocalShareBanner = _ctrl.isScreenSharing && !onHold;
    final mediaPadding = MediaQuery.paddingOf(context);
    final topInset = mediaPadding.top;
    final bottomInset = mediaPadding.bottom;

    final Widget body;
    if (onHold) {
      body = _buildHoldBody(key: const ValueKey('hold_layout'));
    } else if (remoteShare != null) {
      body = _buildScreenShareBody(
        key: const ValueKey('screen_share_layout'),
        share: remoteShare,
        bottomInset: bottomInset,
      );
    } else if (showGrid) {
      body = _buildGroupBody(
        key: const ValueKey('group_layout'),
        topInset: topInset,
        bottomInset: bottomInset,
      );
    } else if (showVideoLayout) {
      body = _buildVideoCallBody(key: const ValueKey('video_layout'));
    } else {
      body = _buildAudioCallBody(key: const ValueKey('audio_layout'));
    }

    return PopScope(
      canPop: _allowNextPop || _ctrl.status == IsometrikCallStatus.ended,
      onPopInvokedWithResult: (bool didPop, dynamic result) {
        if (didPop) return;
        unawaited(_completeSystemPopIfAllowed(result));
      },
      child: Scaffold(
        backgroundColor: _cfg.backgroundColor,
        body: Stack(
          children: <Widget>[
            Positioned.fill(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 280),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                child: body,
              ),
            ),
            // Keeps the header and controls readable on top of video.
            if (showVideoLayout && !showGrid)
              Positioned.fill(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        stops: const <double>[0, 0.22, 0.75, 1],
                        colors: <Color>[
                          Colors.black.withValues(alpha: 0.5),
                          Colors.transparent,
                          Colors.transparent,
                          Colors.black.withValues(alpha: 0.55),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            if (_showIncomingBlur && _ctrl.hasVideo)
              Positioned.fill(
                child: IgnorePointer(
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                    child: Container(
                      color: Colors.black.withValues(alpha: 0.24),
                    ),
                  ),
                ),
              ),
            Positioned(
              top: topInset + 12,
              // Clear of the round buttons in both top corners.
              left: 64,
              right: 64,
              child:
                  _hostBuilt(_cfg.headerBuilder) ??
                  _buildTopSection(
                    showVideoLayout: showVideoLayout,
                    showGrid: showGrid,
                  ),
            ),
            Positioned(
              top: topInset + 14,
              left: 14,
              child: _TopOverlayIconButton(
                icon: Icons.close_fullscreen_rounded,
                semanticLabel: _str.minimize,
                onTap: () => unawaited(_minimizeCallView()),
              ),
            ),
            if ((_cfg.allowAddParticipants || _ctrl.isMultiParty) && !isEnded)
              Positioned(
                top: topInset + 14,
                right: 14,
                child: _TopOverlayIconButton(
                  icon: _ctrl.isMultiParty
                      ? Icons.group_rounded
                      : Icons.person_add_alt_1_rounded,
                  semanticLabel: _ctrl.isMultiParty
                      ? _str.participants
                      : _str.addPeople,
                  onTap: _openParticipants,
                ),
              ),
            Positioned(
              top: topInset + 100,
              left: 24,
              right: 24,
              child: IgnorePointer(
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 220),
                  child: _noticeText == null
                      ? const SizedBox.shrink()
                      : _NoticePill(
                          key: ValueKey<String>(_noticeText!),
                          text: _noticeText!,
                        ),
                ),
              ),
            ),
            if (permissionBlocked)
              Positioned(
                top: topInset + 108,
                left: 12,
                right: 12,
                child: _buildPermissionFallbackCard(),
              ),
            if (!isEnded &&
                (showLocalShareBanner ||
                    peerOnHold ||
                    (_ctrl.isVideoUpgradePending && videoReq == null)))
              Positioned(
                left: 12,
                right: 12,
                bottom: bottomInset + 120,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (peerOnHold) _buildPeerOnHoldBanner(),
                    if (peerOnHold &&
                        (showLocalShareBanner || _ctrl.isVideoUpgradePending))
                      const SizedBox(height: 8),
                    if (_ctrl.isVideoUpgradePending && videoReq == null)
                      _buildVideoUpgradePendingChip(),
                    if (showLocalShareBanner && _ctrl.isVideoUpgradePending)
                      const SizedBox(height: 8),
                    if (showLocalShareBanner) _buildLocalScreenShareBanner(),
                  ],
                ),
              ),
            if (videoReq != null)
              Positioned.fill(
                child:
                    _cfg.videoUpgradeRequestBuilder?.call(
                      context,
                      _ctrl,
                      videoReq,
                      _acceptVideoUpgrade,
                      _declineVideoUpgrade,
                    ) ??
                    Center(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 24),
                        child: _buildVideoUpgradeBanner(videoReq),
                      ),
                    ),
              ),
            Positioned(
              left: 12,
              right: 12,
              bottom: bottomInset + 28,
              child:
                  _hostBuilt(_cfg.controlsBuilder) ??
                  _buildModernControls(isEnded, permissionBlocked),
            ),
            if (_showIncomingBlur && _ctrl.hasVideo)
              Positioned(
                left: 12,
                right: 12,
                bottom: bottomInset + 128,
                child: Center(
                  child: FilledButton.icon(
                    onPressed: () {
                      if (!_canRevealIncomingBlur) {
                        return;
                      }
                      setState(() {
                        _incomingBlurRevealed = true;
                      });
                    },
                    style: FilledButton.styleFrom(
                      backgroundColor:
                          _cfg.unblurButtonBackgroundColor ??
                          theme.surfaceColor,
                      foregroundColor:
                          _cfg.unblurButtonForegroundColor ??
                          theme.onSurfaceColor,
                    ),
                    icon: const Icon(Icons.visibility_rounded),
                    label: Text(_cfg.unblurButtonText),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Default sub-widgets
  // ---------------------------------------------------------------------------

  BoxDecoration get _backgroundDecoration => BoxDecoration(
    gradient: LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: switch (_theme.backgroundGradient) {
        final List<Color> c when c.length >= 2 => c,
        final List<Color> c when c.length == 1 => <Color>[c.first, c.first],
        _ => <Color>[_cfg.backgroundColor, _cfg.backgroundColor],
      },
    ),
  );

  Widget _buildAudioCallBody({Key? key}) {
    return DecoratedBox(
      key: key,
      decoration: _backgroundDecoration,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: _hostBuilt(_cfg.avatarBuilder) ?? _buildDefaultAvatar(),
        ),
      ),
    );
  }

  /// Group call (audio or video): everyone in a tile grid between the header
  /// and the controls, your own tile last (floating once the grid scrolls).
  Widget _buildGroupBody({
    Key? key,
    required double topInset,
    required double bottomInset,
  }) {
    final theme = _theme;
    final room = _ctrl.liveKit.currentRoom;
    final remotes =
        room?.remoteParticipants.values.toList() ?? <RemoteParticipant>[];
    final offStyle = _cameraOffStyle(context);
    final tiles = _remoteGridTiles(remotes, offStyle);
    final self = _selfGridTile(offStyle);
    return DecoratedBox(
      key: key,
      decoration: _backgroundDecoration,
      child: Padding(
        padding: EdgeInsets.fromLTRB(8, topInset + 96, 8, bottomInset + 116),
        child: IsometrikParticipantGrid(
          tiles: tiles,
          pinned: self,
          spacing: theme.tileSpacing,
        ),
      ),
    );
  }

  /// One [_GridTile] per remote, in [remotes] order (the room's order, so
  /// "Participant N" fallback names stay stable). Shared by the group grid and
  /// the strip under a shared screen.
  List<Widget> _remoteGridTiles(
    List<RemoteParticipant> remotes,
    _CameraOffStyle offStyle,
  ) {
    // 1:1 shows the name and photo the host app passed in.
    final usePeer = _usesPeerForSingleRemote(remotes.length);
    return <Widget>[
      for (var i = 0; i < remotes.length; i++)
        Builder(
          key: ValueKey<String>('tile_${remotes[i].identity}'),
          builder: (BuildContext context) {
            final participant = remotes[i];
            final profile = usePeer
                ? IsometrikParticipantProfile(
                    name: _ctrl.peerName,
                    imageUrl: _ctrl.peerImageUrl,
                  )
                : _profileFor(participant, i + 1);
            return _GridTile(
              label: profile.name,
              track: _firstVideoTrack(participant),
              identity: _TileIdentity(
                name: profile.name,
                imageUrl: profile.imageUrl,
                isSpeaking: participant.isSpeaking,
              ),
              micOff: !participant.isMicrophoneEnabled(),
              onHold: _ctrl.isParticipantOnHold(participant.identity),
              offStyle: offStyle,
            );
          },
        ),
    ];
  }

  /// Your own tile: camera (with flip button when there is room) or avatar.
  Widget _selfGridTile(_CameraOffStyle offStyle) {
    final canFlipCamera =
        _ctrl.status != IsometrikCallStatus.ended &&
        !_ctrl.hasMissingPermissions &&
        _ctrl.isLocalVideoEnabled;
    final localTrack = _ctrl.isLocalVideoEnabled
        ? _firstVideoTrack(_ctrl.liveKit.currentRoom?.localParticipant)
        : null;
    return _GridTile(
      key: const ValueKey<String>('tile_self'),
      label: _str.you,
      track: localTrack,
      identity: _localIdentity,
      micOff: _ctrl.isMuted,
      offStyle: offStyle,
      action: localTrack == null
          ? null
          : _VideoOverlayActionButton(
              icon: Icons.cameraswitch_rounded,
              semanticLabel: _str.flipCamera,
              enabled: canFlipCamera,
              onTap: () =>
                  _runAction(_ctrl.flipCamera, label: 'flip_camera_grid'),
            ),
    );
  }

  Widget _buildVideoCallBody({Key? key}) {
    final room = _ctrl.liveKit.currentRoom;
    final localTrack = room == null
        ? _localPreviewTrack
        : _firstVideoTrack(room.localParticipant);
    final remoteParticipants =
        room?.remoteParticipants.values.toList() ?? <RemoteParticipant>[];
    // 1:1 uses the name and photo the host app passed in. In a group call
    // those describe the group, so each tile resolves its own participant.
    final usePeerForTile = _usesPeerForSingleRemote(remoteParticipants.length);
    _ParticipantVideoTileData remoteTileFor(int i) {
      final participant = remoteParticipants[i];
      final profile = usePeerForTile
          ? IsometrikParticipantProfile(
              name: _ctrl.peerName,
              imageUrl: _ctrl.peerImageUrl,
            )
          : _profileFor(participant, i + 1);
      final displayName = profile.name;
      final imageUrl = profile.imageUrl;
      return _ParticipantVideoTileData(
        label: participant.identity,
        track: _firstVideoTrack(participant),
        name: displayName,
        imageUrl: imageUrl,
        identity: _TileIdentity(
          name: displayName,
          imageUrl: imageUrl,
          isSpeaking: participant.isSpeaking,
        ),
      );
    }

    final remoteTiles = <_ParticipantVideoTileData>[
      for (var i = 0; i < remoteParticipants.length; i++) remoteTileFor(i),
    ];

    if (remoteTiles.isEmpty && _ctrl.status != IsometrikCallStatus.connected) {
      return _buildCallingUI(localTrack);
    }
    // Several remotes use [_buildGroupBody]; this is the 1:1 layout.
    return _buildOneToOneVideoBody(
      key: key,
      remoteTile: remoteTiles.isEmpty ? null : remoteTiles.first,
      localTrack: localTrack,
    );
  }

  /// Video call still dialling: your camera full screen (or the callee's
  /// avatar while the camera is off).
  Widget _buildCallingUI(VideoTrack? localTrack) {
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        if (localTrack != null)
          VideoTrackRenderer(localTrack, fit: VideoViewFit.cover)
        else
          DecoratedBox(
            decoration: _backgroundDecoration,
            child: _buildDefaultAvatar(),
          ),
      ],
    );
  }

  Widget _buildOneToOneVideoBody({
    Key? key,
    required _ParticipantVideoTileData? remoteTile,
    required VideoTrack? localTrack,
  }) {
    final canFlipCamera =
        _ctrl.status != IsometrikCallStatus.ended &&
        !_ctrl.hasMissingPermissions &&
        _ctrl.isLocalVideoEnabled;
    final showLocalInFullscreen = _showLocalInFullscreen;
    final fullScreenLabel = showLocalInFullscreen
        ? 'You'
        : (remoteTile?.label ?? _ctrl.peerName);
    final fullScreenTrack = showLocalInFullscreen
        ? localTrack
        : remoteTile?.track;
    final pipLabel = showLocalInFullscreen
        ? (remoteTile?.label ?? _ctrl.peerName)
        : 'You';
    final pipTrack = showLocalInFullscreen ? remoteTile?.track : localTrack;
    final offStyle = _cameraOffStyle(context);
    // No remote yet → identity stays null and the tile falls back to the
    // profile avatar (name + photo) instead of a frozen video frame.
    final remoteIdentity = remoteTile?.identity;
    final fullScreenIdentity = showLocalInFullscreen
        ? _localIdentity
        : remoteIdentity;
    final pipIdentity = showLocalInFullscreen ? remoteIdentity : _localIdentity;
    final remoteName = remoteTile?.name ?? _ctrl.peerName;
    final remoteImageUrl = remoteTile?.imageUrl ?? _ctrl.peerImageUrl;
    final selfName = _selfName;

    return LayoutBuilder(
      key: key,
      builder: (BuildContext context, BoxConstraints constraints) {
        final canvasSize = Size(constraints.maxWidth, constraints.maxHeight);
        final lastSize = _lastPipCanvasSize;
        final shouldReanchorFromCorner =
            !_isDraggingPip &&
            lastSize != null &&
            ((lastSize.width - canvasSize.width).abs() > 0.5 ||
                (lastSize.height - canvasSize.height).abs() > 0.5);
        final rawPipOffset = shouldReanchorFromCorner
            ? _offsetForCorner(_pipCorner, canvasSize)
            : (_pipOffset ?? _offsetForCorner(_pipCorner, canvasSize));
        final pipOffset = _clampPipOffset(rawPipOffset, canvasSize);
        if (_pipOffset == null ||
            pipOffset != rawPipOffset ||
            _lastPipCanvasSize != canvasSize) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            setState(() {
              _pipOffset = pipOffset;
              _lastPipCanvasSize = canvasSize;
            });
          });
        }

        return Stack(
          children: <Widget>[
            Positioned.fill(
              child: _VideoTile(
                label: fullScreenLabel,
                track: fullScreenTrack,
                name: showLocalInFullscreen ? selfName : remoteName,
                imageUrl: showLocalInFullscreen ? null : remoteImageUrl,
                borderRadius: 0,
                showLabelPill: false,
                ignoreVideoGestures: true,
                identity: fullScreenIdentity,
                offStyle: offStyle,
              ),
            ),
            AnimatedPositioned(
              duration: _isDraggingPip
                  ? Duration.zero
                  : const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              left: pipOffset.dx,
              top: pipOffset.dy,
              width: _pipSize.width,
              height: _pipSize.height,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _swapVideoTiles,
                onPanStart: (_) {
                  setState(() {
                    _isDraggingPip = true;
                  });
                },
                onPanUpdate: (DragUpdateDetails details) {
                  setState(() {
                    final current = _pipOffset ?? pipOffset;
                    _pipOffset = _clampPipOffset(
                      current + details.delta,
                      canvasSize,
                    );
                  });
                },
                onPanEnd: (_) {
                  setState(() {
                    _isDraggingPip = false;
                    final current = _pipOffset ?? pipOffset;
                    final snapped = _snapToNearestCorner(current, canvasSize);
                    _pipOffset = snapped;
                    _pipCorner = _cornerForOffset(snapped, canvasSize);
                  });
                },
                child: Stack(
                  fit: StackFit.expand,
                  children: <Widget>[
                    _VideoTile(
                      label: pipLabel,
                      track: pipTrack,
                      name: showLocalInFullscreen ? remoteName : selfName,
                      imageUrl: showLocalInFullscreen ? remoteImageUrl : null,
                      borderRadius: 16,
                      showLabelPill: false,
                      ignoreVideoGestures: true,
                      identity: pipIdentity,
                      offStyle: offStyle,
                      compact: true,
                    ),
                    if (!showLocalInFullscreen)
                      Positioned(
                        top: 6,
                        right: 6,
                        child: _VideoOverlayActionButton(
                          icon: Icons.cameraswitch_rounded,
                          enabled: canFlipCamera,
                          onTap: () => _runAction(
                            _ctrl.flipCamera,
                            label: 'flip_camera_overlay',
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            if (showLocalInFullscreen)
              Positioned(
                top: 86,
                right: 20,
                child: _VideoOverlayActionButton(
                  icon: Icons.cameraswitch_rounded,
                  enabled: canFlipCamera,
                  onTap: () => _runAction(
                    _ctrl.flipCamera,
                    label: 'flip_camera_overlay',
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildDefaultAvatar() {
    // Pulsing ring animation for calling/ringing states.
    final showPulse =
        _ctrl.status == IsometrikCallStatus.calling ||
        _ctrl.status == IsometrikCallStatus.ringing;

    return Center(
      child: Stack(
        alignment: Alignment.center,
        children: <Widget>[
          if (showPulse)
            _PulsingRing(
              diameter: 190,
              color: _theme.onSurfaceColor.withValues(alpha: 0.24),
            ),
          _ProfileAvatar(
            name: _ctrl.peerName,
            imageUrl: _ctrl.peerImageUrl,
            size: 112,
          ),
        ],
      ),
    );
  }

  void _acceptVideoUpgrade() => _runAction(
    () => _ctrl.respondToVideoUpgrade(accept: true),
    label: 'video_upgrade_accept',
  );

  void _declineVideoUpgrade() => _runAction(
    () => _ctrl.respondToVideoUpgrade(accept: false),
    label: 'video_upgrade_decline',
  );

  /// "Asha wants to switch to video" — WhatsApp-style ask on a 1:1 audio
  /// call. Replace with [IsometrikCallPageConfig.videoUpgradeRequestBuilder].
  Widget _buildVideoUpgradeBanner(IsometrikMeeting meeting) {
    final theme = _theme;
    final s = _str;
    final sender = meeting.senderName?.trim() ?? '';
    final name = sender.isNotEmpty ? sender : _ctrl.peerName;
    final busy = _ctrl.isPublishBusy;
    return Material(
      color: Colors.transparent,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 340),
        padding: const EdgeInsets.fromLTRB(20, 22, 20, 16),
        decoration: BoxDecoration(
          color: theme.surfaceColor,
          borderRadius: BorderRadius.circular(theme.cardRadius),
          boxShadow: const <BoxShadow>[
            BoxShadow(
              color: Color(0x66000000),
              blurRadius: 24,
              offset: Offset(0, 10),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            _ProfileAvatar(
              name: name,
              imageUrl: _ctrl.isMultiParty ? null : _ctrl.peerImageUrl,
              size: 56,
            ),
            const SizedBox(height: 14),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  Icons.videocam_rounded,
                  color: theme.accentColor,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    s.videoUpgradeRequest(name),
                    textAlign: TextAlign.center,
                    style: theme.resolvedBodyStyle.copyWith(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),
            Row(
              children: <Widget>[
                Expanded(
                  child: OutlinedButton(
                    onPressed: busy ? null : _declineVideoUpgrade,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: theme.onSurfaceColor,
                      side: BorderSide(color: theme.mutedTextColor),
                      shape: const StadiumBorder(),
                      minimumSize: const Size.fromHeight(44),
                    ),
                    child: Text(s.videoUpgradeDecline),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    onPressed: busy ? null : _acceptVideoUpgrade,
                    style: FilledButton.styleFrom(
                      backgroundColor: theme.accentColor,
                      foregroundColor: theme.onAccentColor,
                      shape: const StadiumBorder(),
                      minimumSize: const Size.fromHeight(44),
                    ),
                    child: Text(s.videoUpgradeAccept),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Your own switch-to-video request is waiting for an answer.
  Widget _buildVideoUpgradePendingChip() {
    final theme = _theme;
    return Center(
      child: Material(
        color: theme.surfaceColor.withValues(alpha: 0.94),
        shape: const StadiumBorder(),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 6, 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              SizedBox.square(
                dimension: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: theme.accentColor,
                ),
              ),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  _str.videoUpgradePending,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.resolvedBodyStyle.copyWith(fontSize: 13),
                ),
              ),
              const SizedBox(width: 6),
              TextButton(
                onPressed: () => _runAction(
                  _ctrl.cancelVideoUpgradeRequest,
                  label: 'video_upgrade_cancel',
                ),
                style: TextButton.styleFrom(
                  foregroundColor: theme.accentColor,
                  visualDensity: VisualDensity.compact,
                  shape: const StadiumBorder(),
                ),
                child: Text(_str.cancel),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPermissionFallbackCard() {
    final theme = _theme;
    return Material(
      color: theme.surfaceColor.withValues(alpha: 0.94),
      borderRadius: BorderRadius.circular(theme.cardRadius),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(Icons.mic_off_rounded, color: theme.dangerColor, size: 20),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _ctrl.permissionsMessage ?? _str.permissionsMissing,
                    style: theme.resolvedBodyStyle.copyWith(fontSize: 13),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: <Widget>[
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => _runAction(
                      _ctrl.retryPermissionFlow,
                      label: 'permission_retry',
                    ),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: theme.onSurfaceColor,
                      side: BorderSide(color: theme.mutedTextColor),
                      shape: const StadiumBorder(),
                    ),
                    child: Text(_str.retry),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    onPressed: () => _runAction(() async {
                      await _ctrl.openPermissionSettings();
                    }, label: 'open_settings'),
                    style: FilledButton.styleFrom(
                      backgroundColor: theme.accentColor,
                      foregroundColor: theme.onAccentColor,
                      shape: const StadiumBorder(),
                    ),
                    child: Text(_str.openSettings),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Runs a host [builder] (header / controls / avatar), rebuilt every
  /// second as well so host widgets that show `controller.elapsed` keep
  /// ticking. `null` when the host gave no builder.
  Widget? _hostBuilt(
    Widget Function(BuildContext, IsometrikCallController)? builder,
  ) {
    if (builder == null) return null;
    return ValueListenableBuilder<Duration>(
      valueListenable: _ctrl.callDuration,
      builder: (BuildContext context, Duration _, Widget? _) =>
          builder(context, _ctrl),
    );
  }

  /// Group / grown call → who's on the call; 1:1 → straight to "Add people".
  void _openParticipants() {
    if (_ctrl.isMultiParty) {
      unawaited(
        _showParticipantsSheet(context: context, ctrl: _ctrl, cfg: _cfg),
      );
    } else if (_cfg.allowAddParticipants) {
      unawaited(_showAddPeopleSheet(context: context, ctrl: _ctrl, cfg: _cfg));
    }
  }

  /// Audio button: output picker when AirPods / headset is connected,
  /// otherwise a plain speaker toggle.
  Future<void> _onAudioButtonTap() async {
    if (_cfg.showAudioRoutePicker && _ctrl.hasExternalAudioDevice) {
      final picked = await _showAudioRouteMenu(
        context: context,
        anchorKey: _audioButtonKey,
        routes: _ctrl.audioRoutes,
        isVideoCall: _ctrl.hasVideo,
        theme: _theme,
        strings: _str,
      );
      if (picked == null || !mounted) return;
      _runAction(
        () => _ctrl.selectAudioRoute(picked),
        label: 'select_audio_route',
      );
      return;
    }
    _runAction(_ctrl.toggleSpeaker, label: 'toggle_speaker');
  }

  Widget _buildModernControls(bool isEnded, bool permissionBlocked) {
    final s = _str;
    final isDisabled = isEnded || permissionBlocked;
    final isVideoCall = _ctrl.hasVideo;
    // Audio call: the camera button adds video (asks first or turns it on,
    // per `videoUpgradeMode`); hidden when upgrades are disabled.
    final showCamera =
        isVideoCall || (_cfg.showVideoUpgradeButton && _ctrl.canToggleCamera);
    final onHold = _ctrl.isOnHold;

    // With AirPods etc. the icon shows the active output; highlighted when
    // audio isn't on the earpiece.
    final route = _ctrl.selectedAudioRoute;
    final showRoute = _cfg.showAudioRoutePicker && _ctrl.hasExternalAudioDevice;
    final audioIcon = showRoute && route != null
        ? _audioRouteIcon(route.type)
        : Icons.volume_up_rounded;
    final audioActive = showRoute && route != null
        ? route.type != IsometrikAudioRouteType.receiver
        : _ctrl.isSpeaker;

    return _CallControlBar(
      items: <_CallControlItem>[
        if (_hasMoreMenu)
          _CallControlItem(
            buttonKey: _moreButtonKey,
            icon: Icons.more_horiz_rounded,
            // Keeps hold / sharing visible while the menu is closed.
            isActive: onHold || _ctrl.isScreenSharing,
            isDisabled: isEnded,
            onTap: isEnded ? null : () => unawaited(_openMoreMenu()),
            semanticLabel: s.moreOptions,
          ),
        _CallControlItem(
          buttonKey: _audioButtonKey,
          icon: audioIcon,
          isActive: audioActive,
          isDisabled: isDisabled,
          onTap: isDisabled ? null : () => unawaited(_onAudioButtonTap()),
          semanticLabel: s.audioOutput,
        ),
        if (showCamera)
          _CallControlItem(
            icon: isVideoCall && !_ctrl.isLocalVideoEnabled
                ? Icons.videocam_off_rounded
                : Icons.videocam_rounded,
            isActive:
                (isVideoCall && _ctrl.isLocalVideoEnabled) ||
                _ctrl.isVideoUpgradePending,
            isDisabled: isDisabled || _ctrl.isPublishBusy || onHold,
            onTap: isDisabled || onHold
                ? null
                : () => _runAction(_ctrl.toggleCamera, label: 'camera'),
            semanticLabel: s.camera,
          ),
        _CallControlItem(
          // WhatsApp: always the slashed mic; filled white while muted.
          icon: Icons.mic_off_rounded,
          isActive: _ctrl.isMuted,
          isDisabled: isDisabled,
          onTap: isDisabled
              ? null
              : () => _runAction(_ctrl.toggleMute, label: 'toggle_mute'),
          semanticLabel: _ctrl.isMuted ? s.unmute : s.mute,
        ),
        _CallControlItem(
          icon: Icons.call_end_rounded,
          isDanger: true,
          isDisabled: isEnded,
          onTap: isEnded
              ? null
              : () => _runAction(_ctrl.endCall, label: 'end_call'),
          semanticLabel: s.endCall,
        ),
      ],
    );
  }

  /// Local user's display name from LiveKit (initials on own camera-off tile).
  /// Empty when unknown (avatar then shows a person icon, not "Y" for "You").
  String get _selfName => _MinimizedCallWindowState._resolveSelfName(
    _ctrl.liveKit.currentRoom?.localParticipant,
  );

  /// Live camera track only — screen shares render in
  /// [_buildScreenShareBody]; a muted (camera-off) track returns `null`.
  VideoTrack? _firstVideoTrack(Participant? participant) =>
      IsometrikCallController.cameraTrackOf(participant);

  _TileIdentity get _localIdentity {
    final local = _ctrl.liveKit.currentRoom?.localParticipant;
    final name = _cfg.localDisplayName?.trim() ?? '';
    return _TileIdentity(
      name: name.isEmpty ? _str.you : name,
      imageUrl: _cfg.localAvatarUrl,
      isSpeaking: !_ctrl.isMuted && (local?.isSpeaking ?? false),
    );
  }

  _CameraOffStyle _cameraOffStyle(BuildContext context) {
    final background = _cfg.cameraOffBackgroundColor ?? _theme.tileColor;
    return _CameraOffStyle(
      background: background,
      accent: _cfg.cameraOffAccentColor ?? _theme.onSurfaceColor,
      dark: ThemeData.estimateBrightnessForColor(background) == Brightness.dark,
    );
  }

  bool get _showShareEntry =>
      _cfg.showScreenShareButton && _ctrl.isScreenShareSupported;

  /// The More (⋯) button is shown when it has at least one entry.
  bool get _hasMoreMenu => _cfg.showHoldButton || _showShareEntry;

  /// Entries of the More (⋯) menu, built when it opens.
  List<_MoreMenuItem> _moreMenuItems() {
    final s = _str;
    final isDisabled =
        _ctrl.status == IsometrikCallStatus.ended ||
        _ctrl.hasMissingPermissions;
    final onHold = _ctrl.isOnHold;
    final sharing = _ctrl.isScreenSharing;
    final shareDisabled =
        isDisabled ||
        _ctrl.isScreenShareBusy ||
        _ctrl.status != IsometrikCallStatus.connected ||
        _ctrl.liveKit.currentRoom == null ||
        // Sharing starts only on an active call; stopping always works.
        (onHold && !sharing);
    return <_MoreMenuItem>[
      if (_cfg.showHoldButton)
        _MoreMenuItem(
          icon: onHold ? Icons.play_arrow_rounded : Icons.pause_rounded,
          label: onHold ? s.resumeCall : s.holdCall,
          isActive: onHold,
          isDisabled:
              isDisabled || _ctrl.isHoldBusy || (!onHold && !_ctrl.canHold),
          onSelected: _toggleHold,
        ),
      if (_showShareEntry)
        _MoreMenuItem(
          icon: sharing
              ? Icons.stop_screen_share_rounded
              : Icons.screen_share_rounded,
          label: sharing ? s.stopSharing : s.shareScreen,
          isActive: sharing,
          isDisabled: shareDisabled,
          onSelected: _toggleScreenShare,
        ),
    ];
  }

  Future<void> _openMoreMenu() => _showMoreOptionsMenu(
    context: context,
    anchorKey: _moreButtonKey,
    items: _moreMenuItems(),
    theme: _theme,
    strings: _str,
  );

  void _toggleHold() => _runAction(_ctrl.toggleHold, label: 'toggle_hold');

  /// Full screen while this user has the call on hold.
  Widget _buildHoldBody({Key? key}) {
    final theme = _theme;
    return DecoratedBox(
      key: key,
      decoration: _backgroundDecoration,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Container(
                width: 96,
                height: 96,
                decoration: BoxDecoration(
                  color: theme.surfaceColor.withValues(alpha: 0.6),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.pause_rounded,
                  size: 48,
                  color: theme.onSurfaceColor,
                ),
              ),
              const SizedBox(height: 20),
              Text(
                _str.callOnHold,
                textAlign: TextAlign.center,
                style: theme.resolvedTitleStyle.merge(_cfg.peerNameTextStyle),
              ),
              const SizedBox(height: 24),
              FilledButton.icon(
                onPressed: _ctrl.isHoldBusy ? null : _toggleHold,
                style: FilledButton.styleFrom(
                  backgroundColor: theme.accentColor,
                  foregroundColor: theme.onAccentColor,
                  shape: const StadiumBorder(),
                ),
                icon: const Icon(Icons.play_arrow_rounded),
                label: Text(_str.resume),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 1:1: the other person put the call on hold.
  Widget _buildPeerOnHoldBanner() {
    final theme = _theme;
    final peer = _ctrl.peerName.trim();
    final name = peer.isNotEmpty ? peer : _str.participantFallbackName(1);
    return Center(
      child: Material(
        color: theme.surfaceColor.withValues(alpha: 0.94),
        shape: const StadiumBorder(),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.pause_rounded, color: theme.accentColor, size: 18),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  _str.peerPutYouOnHold(name),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.resolvedBodyStyle.copyWith(fontSize: 13),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _toggleScreenShare() {
    _runAction(() async {
      final message = await _ctrl.toggleScreenShare();
      if (message == null || !mounted) return;
      _noticeTimer?.cancel();
      setState(() => _noticeText = message);
      _noticeTimer = Timer(const Duration(milliseconds: 2800), () {
        if (mounted) setState(() => _noticeText = null);
      });
    }, label: 'toggle_screen_share');
  }

  double get _shareMaxZoom => math.max(1, _cfg.screenShareMaxZoom);

  void _onShareZoomChanged() {
    final scale = _shareZoom.value.getMaxScaleOnAxis();
    final level = (scale * 10).round() / 10;
    if (level == _shareZoomLevel || !mounted) return;
    setState(() => _shareZoomLevel = level);
  }

  void _onShareZoomTick() {
    final tween = _shareZoomTween;
    if (tween != null) _shareZoom.value = tween.value;
  }

  void _animateShareZoomTo(Matrix4 target) {
    _shareZoomTween = Matrix4Tween(
      begin: _shareZoom.value.clone(),
      end: target,
    ).animate(CurvedAnimation(parent: _shareZoomAnim, curve: Curves.easeOut));
    _shareZoomAnim.forward(from: 0);
  }

  void _resetShareZoom() => _animateShareZoomTo(Matrix4.identity());

  /// Double-tap: zoom in around the tapped point, or back out to fit.
  void _toggleShareZoom() {
    if (_shareZoom.value.getMaxScaleOnAxis() > 1.01) {
      _resetShareZoom();
      return;
    }
    final scale = math.min(2.5, _shareMaxZoom);
    if (scale <= 1) return;
    final p = _shareDoubleTapPos ?? Offset.zero;
    _animateShareZoomTo(
      Matrix4.identity()
        ..translateByDouble(-p.dx * (scale - 1), -p.dy * (scale - 1), 0, 1)
        ..scaleByDouble(scale, scale, 1, 1),
    );
  }

  /// A new shared screen always starts fitted to the view, with the
  /// participant strip showing.
  void _syncShareZoomTrack(String sid) {
    if (_shareZoomTrackSid == sid) return;
    final first = _shareZoomTrackSid == null;
    _shareZoomTrackSid = sid;
    _shareStripCollapsed = false; // people are visible when a share starts
    if (first) return;
    _shareZoomAnim.stop();
    _shareZoomTween = null;
    _shareZoomLevel = 1; // before the value, so its listener has nothing to do
    _shareZoom.value = Matrix4.identity();
  }

  Widget _buildShareZoomChip() {
    return Material(
      color: _theme.scrimColor,
      shape: const StadiumBorder(),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: _resetShareZoom,
        child: Tooltip(
          message: _str.resetZoom,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 10, 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  '${_shareZoomLevel.toStringAsFixed(1)}x',
                  style: _theme.resolvedBodyStyle.copyWith(fontSize: 13),
                ),
                const SizedBox(width: 6),
                Icon(
                  Icons.zoom_out_map_rounded,
                  color: _theme.onSurfaceColor,
                  size: 16,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _presenterName(RemoteParticipant participant) {
    final remotes = _ctrl.liveKit.currentRoom?.remoteParticipants.length ?? 0;
    // 1:1 — the host app already gave us a friendly peer name.
    if (_usesPeerForSingleRemote(remotes)) return _ctrl.peerName;
    return _profileFor(participant, 1).name;
  }

  /// Remote participant is presenting: the shared screen on stage (contain,
  /// so nothing is cropped) and everyone in a strip under it — beside it in
  /// landscape — presenter first, you last. The strip can be collapsed.
  Widget _buildScreenShareBody({
    Key? key,
    required ({RemoteParticipant participant, VideoTrack track}) share,
    required double bottomInset,
  }) {
    final room = _ctrl.liveKit.currentRoom;
    final remotes =
        room?.remoteParticipants.values.toList() ?? <RemoteParticipant>[];
    final offStyle = _cameraOffStyle(context);
    final remoteTiles = _remoteGridTiles(remotes, offStyle);
    final presenterAt = remotes.indexWhere(
      (RemoteParticipant p) => p.identity == share.participant.identity,
    );
    final people = <Widget>[
      if (presenterAt >= 0) remoteTiles[presenterAt],
      for (var i = 0; i < remoteTiles.length; i++)
        if (i != presenterAt) remoteTiles[i],
      _selfGridTile(offStyle),
    ];
    final topInset = MediaQuery.paddingOf(context).top;
    final zoomable = _cfg.allowScreenShareZoom && _shareMaxZoom > 1;
    Widget screen = VideoTrackRenderer(
      share.track,
      key: ValueKey<String>('screen_${share.track.sid}'),
      fit: VideoViewFit.contain,
    );
    if (zoomable) {
      screen = GestureDetector(
        onDoubleTapDown: (TapDownDetails d) =>
            _shareDoubleTapPos = d.localPosition,
        onDoubleTap: _toggleShareZoom,
        child: InteractiveViewer(
          key: const ValueKey<String>('screen_share_zoom'),
          transformationController: _shareZoom,
          minScale: 1,
          maxScale: _shareMaxZoom,
          clipBehavior: Clip.hardEdge,
          onInteractionStart: (_) {
            _shareZoomAnim.stop();
            _shareZoomTween = null;
          },
          child: screen,
        ),
      );
    }
    final spacing = _theme.tileSpacing;
    return Stack(
      key: key,
      fit: StackFit.expand,
      children: <Widget>[
        ColoredBox(color: _cfg.backgroundColor),
        Padding(
          padding: EdgeInsets.only(
            top: topInset + 96,
            bottom: bottomInset + 112,
          ),
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              final landscape = constraints.maxWidth > constraints.maxHeight;
              final axis = landscape ? Axis.vertical : Axis.horizontal;
              final strip = _shareStripCollapsed
                  ? const SizedBox.shrink()
                  : Padding(
                      padding: landscape
                          ? EdgeInsets.only(right: 8 + spacing)
                          : const EdgeInsets.symmetric(horizontal: 8),
                      child: IsometrikParticipantStrip(
                        key: const ValueKey<String>('screen_share_strip'),
                        tiles: people,
                        axis: axis,
                        tileSize: landscape
                            ? const Size(128, 96)
                            : const Size(84, 112),
                        spacing: spacing,
                      ),
                    );
              final children = <Widget>[
                Expanded(child: screen),
                Center(
                  child: Padding(
                    padding: EdgeInsets.all(spacing),
                    child: _buildShareStripHandle(
                      axis: axis,
                      count: people.length,
                    ),
                  ),
                ),
                AnimatedSize(
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  alignment: landscape
                      ? Alignment.centerLeft
                      : Alignment.topCenter,
                  child: strip,
                ),
              ];
              return landscape
                  ? Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: children,
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: children,
                    );
            },
          ),
        ),
        Positioned(
          top: topInset + 100,
          left: 0,
          right: 0,
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: _theme.scrimColor,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(
                    Icons.screen_share_rounded,
                    color: _theme.onSurfaceColor,
                    size: 16,
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      _str.presenting(_presenterName(share.participant)),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _theme.resolvedBodyStyle.copyWith(fontSize: 13),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (zoomable && _shareZoomLevel > 1)
          Positioned(
            top: topInset + 136,
            left: 0,
            right: 0,
            child: Center(child: _buildShareZoomChip()),
          ),
      ],
    );
  }

  /// Small pill that hides / shows the participant strip under (or, in
  /// landscape, beside) a shared screen. Collapsed, it shows how many people
  /// are in the call.
  Widget _buildShareStripHandle({required Axis axis, required int count}) {
    final collapsed = _shareStripCollapsed;
    final horizontal = axis == Axis.horizontal;
    final chevron = horizontal
        ? (collapsed
              ? Icons.keyboard_arrow_up_rounded
              : Icons.keyboard_arrow_down_rounded)
        : (collapsed
              ? Icons.chevron_left_rounded
              : Icons.chevron_right_rounded);
    final label = collapsed ? _str.showParticipants : _str.hideParticipants;
    final color = _theme.onSurfaceColor;
    return Tooltip(
      message: label,
      child: Material(
        color: _theme.scrimColor,
        shape: const StadiumBorder(),
        child: InkWell(
          key: const ValueKey<String>('screen_share_strip_toggle'),
          customBorder: const StadiumBorder(),
          onTap: () => setState(() => _shareStripCollapsed = !collapsed),
          child: Padding(
            padding: horizontal
                ? const EdgeInsets.symmetric(horizontal: 14, vertical: 2)
                : const EdgeInsets.symmetric(horizontal: 2, vertical: 14),
            child: Flex(
              direction: axis,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(chevron, color: color, size: 20),
                if (collapsed) ...<Widget>[
                  Icon(Icons.people_alt_rounded, color: color, size: 16),
                  const SizedBox(width: 4, height: 4),
                  Text(
                    '$count',
                    style: _theme.resolvedBodyStyle.copyWith(fontSize: 12),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Shown on the sharer's device. We never render our own screen back
  /// (infinite mirror); just make the state obvious with a quick Stop.
  Widget _buildLocalScreenShareBanner() {
    final theme = _theme;
    return Center(
      child: Material(
        color: theme.surfaceColor.withValues(alpha: 0.94),
        shape: const StadiumBorder(),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.screen_share_rounded,
                color: theme.accentColor,
                size: 18,
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  _str.youAreSharing,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.resolvedBodyStyle.copyWith(fontSize: 13),
                ),
              ),
              const SizedBox(width: 10),
              TextButton(
                onPressed: _ctrl.isScreenShareBusy ? null : _toggleScreenShare,
                style: TextButton.styleFrom(
                  backgroundColor: theme.dangerColor,
                  foregroundColor: Colors.white,
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  shape: const StadiumBorder(),
                ),
                child: Text(_str.stop),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTopSection({
    required bool showVideoLayout,
    required bool showGrid,
  }) {
    final theme = _theme;
    final titleStyle = theme.resolvedTitleStyle.merge(_cfg.peerNameTextStyle);
    final statusStyle = theme.resolvedStatusStyle.merge(_cfg.statusTextStyle);

    // Group: the group name on top (same on every device), and the people
    // who have joined underneath. Never raw user ids.
    final room = _ctrl.liveKit.currentRoom;
    final remoteParticipants =
        room?.remoteParticipants.values.toList() ?? <RemoteParticipant>[];
    final isGroupCall = _ctrl.isMultiParty;
    final participantNames = isGroupCall
        ? _participantSummary(<String>[
            for (var i = 0; i < remoteParticipants.length; i++)
              _profileFor(remoteParticipants[i], i + 1).name,
          ])
        : '';
    final peerName = _ctrl.peerName.trim();
    // A 1:1 call that had people added: "Asha & Ravi", like WhatsApp.
    final grownFromOneToOne = isGroupCall && !_ctrl.isGroupCall;
    final String headerName;
    if (grownFromOneToOne) {
      headerName = _joinNames(_grownCallNames(remoteParticipants));
    } else if (!isGroupCall || peerName.isNotEmpty) {
      headerName = _ctrl.peerName;
    } else {
      headerName = participantNames.isNotEmpty
          ? participantNames
          : _str.groupCall;
    }
    final showParticipantLine =
        !grownFromOneToOne &&
        participantNames.isNotEmpty &&
        participantNames != headerName;
    // The grid shows mute on your own tile; 1:1 video needs the reminder.
    final showMutedChip =
        showVideoLayout &&
        !showGrid &&
        _ctrl.status == IsometrikCallStatus.connected &&
        _ctrl.isMuted;

    return Semantics(
      liveRegion: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const SizedBox(height: 8),
          Text(
            headerName,
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: titleStyle,
          ),
          if (showParticipantLine) ...<Widget>[
            const SizedBox(height: 2),
            Text(
              participantNames,
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: statusStyle.copyWith(fontSize: 12),
            ),
          ],
          const SizedBox(height: 4),
          _buildStatusLine(statusStyle),
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 200),
            child: !showMutedChip
                ? const SizedBox.shrink(key: ValueKey('no_chip'))
                : Padding(
                    key: const ValueKey('muted_chip'),
                    padding: const EdgeInsets.only(top: 8),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: theme.scrimColor,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Icon(
                            Icons.mic_off_rounded,
                            size: 14,
                            color: theme.onSurfaceColor,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            _str.youAreMuted,
                            style: theme.resolvedBodyStyle.copyWith(
                              fontSize: 13,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  /// "Calling…" / "Ringing…" / live timer / "Call ended". The timer listens
  /// to [IsometrikCallController.callDuration] so only this text rebuilds
  /// every second.
  Widget _buildStatusLine(TextStyle style) {
    if (_ctrl.status == IsometrikCallStatus.connected &&
        !_ctrl.isReconnecting) {
      return ValueListenableBuilder<Duration>(
        valueListenable: _ctrl.callDuration,
        builder: (BuildContext context, Duration d, Widget? _) => Text(
          IsometrikCallController.formatDuration(d),
          textAlign: TextAlign.center,
          style: style,
        ),
      );
    }
    return Text(
      _ctrl.isReconnecting
          ? _str.reconnecting
          : _statusLabel(_ctrl.status, _str),
      textAlign: TextAlign.center,
      style: style,
    );
  }

  /// Everyone on a 1:1 call that had people added, without yourself:
  /// the meeting members once loaded, else the peer plus who has joined.
  List<String> _grownCallNames(List<RemoteParticipant> remotes) {
    final selfId = _ctrl.localUserId?.trim() ?? '';
    final names = <String>[
      for (final m in _ctrl.meetingMembers)
        if (m.userId != selfId && !m.hasLeft) _memberDisplayName(m),
    ];
    if (names.isNotEmpty) return names;
    final peer = _ctrl.peerName.trim();
    return <String>{
      if (peer.isNotEmpty) peer,
      for (var i = 0; i < remotes.length; i++)
        _profileFor(remotes[i], i + 1).name,
    }.toList();
  }

  /// "Asha & Ravi", "Asha, Ravi & Meena", "Asha, Ravi, Meena +2".
  static String _joinNames(List<String> names) {
    if (names.isEmpty) return '';
    if (names.length == 1) return names.first;
    if (names.length <= 3) {
      return '${names.sublist(0, names.length - 1).join(', ')} & ${names.last}';
    }
    return _participantSummary(names);
  }

  /// "Asha, Ravi, Meena +2" — first three names, then a count.
  static String _participantSummary(List<String> names) {
    if (names.length <= 3) return names.join(', ');
    return '${names.take(3).join(', ')} +${names.length - 3}';
  }
}

/// Status line text for every state except the live timer.
String _statusLabel(IsometrikCallStatus status, IsometrikCallStrings s) =>
    switch (status) {
      IsometrikCallStatus.calling => s.calling,
      IsometrikCallStatus.ringing => s.ringing,
      IsometrikCallStatus.connecting => s.connecting,
      IsometrikCallStatus.connected => '',
      IsometrikCallStatus.ended => s.callEnded,
    };

/// Short message over the call (someone joined, request declined…).
class _NoticePill extends StatelessWidget {
  const _NoticePill({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = IsometrikCallThemeScope.of(context);
    return Center(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: theme.surfaceColor.withValues(alpha: 0.94),
          borderRadius: BorderRadius.circular(20),
        ),
        child: Text(
          text,
          textAlign: TextAlign.center,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: theme.resolvedBodyStyle.copyWith(fontSize: 13),
        ),
      ),
    );
  }
}

/// One participant in the group grid: video, or the camera-off avatar, with
/// a name pill (and mic-off badge) and a border while they speak.
class _GridTile extends StatelessWidget {
  const _GridTile({
    super.key,
    required this.label,
    required this.identity,
    required this.offStyle,
    this.track,
    this.micOff = false,
    this.onHold = false,
    this.action,
  });

  final String label;
  final _TileIdentity identity;
  final _CameraOffStyle offStyle;
  final VideoTrack? track;
  final bool micOff;

  /// This participant put the call on hold.
  final bool onHold;

  /// Small button in the top-right corner (e.g. flip camera).
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final theme = IsometrikCallThemeScope.of(context);
    final radius = BorderRadius.circular(theme.tileRadius);
    final videoTrack = track;
    return Semantics(
      label: label,
      child: RepaintBoundary(
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final compact =
                constraints.maxWidth < 140 || constraints.maxHeight < 140;
            return Stack(
              fit: StackFit.expand,
              children: <Widget>[
                ClipRRect(
                  borderRadius: radius,
                  child: videoTrack != null
                      ? VideoTrackRenderer(
                          videoTrack,
                          key: ValueKey<String>('video_${videoTrack.sid}'),
                          fit: VideoViewFit.cover,
                        )
                      : _CameraOffTile(
                          identity: identity,
                          style: offStyle,
                          compact: compact,
                          showName: false,
                        ),
                ),
                // Speaking border, drawn above the video.
                IgnorePointer(
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 160),
                    decoration: BoxDecoration(
                      borderRadius: radius,
                      border: Border.all(
                        color: identity.isSpeaking && !micOff
                            ? theme.speakingColor
                            : Colors.transparent,
                        width: 2.5,
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: 6,
                  right: 6,
                  bottom: 6,
                  child: Align(
                    alignment: Alignment.bottomLeft,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: theme.scrimColor,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          if (onHold || micOff) ...<Widget>[
                            Icon(
                              onHold
                                  ? Icons.pause_rounded
                                  : Icons.mic_off_rounded,
                              size: 13,
                              color: theme.onSurfaceColor,
                            ),
                            const SizedBox(width: 4),
                          ],
                          Flexible(
                            child: Text(
                              onHold
                                  ? '$label · ${IsometrikCallThemeScope.stringsOf(context).onHold}'
                                  : label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.resolvedTileNameStyle.copyWith(
                                fontSize: compact ? 11 : null,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (action != null && !compact)
                  Positioned(top: 6, right: 6, child: action!),
              ],
            );
          },
        ),
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// Private helper widgets
// -----------------------------------------------------------------------------

class _ParticipantVideoTileData {
  const _ParticipantVideoTileData({
    required this.label,
    required this.track,
    this.name = '',
    this.imageUrl,
    this.identity,
  });

  final String label;
  final VideoTrack? track;

  /// Display name / photo used when [identity] is unset. [_VideoTile] then
  /// falls back to [_ProfileAvatar] instead of a frozen video frame.
  final String name;
  final String? imageUrl;

  /// Who this tile belongs to. With a camera-off style, [_CameraOffTile]
  /// draws the avatar, name, and speaking indicator.
  final _TileIdentity? identity;
}

/// Who a tile belongs to — drawn when their camera is off.
class _TileIdentity {
  const _TileIdentity({
    required this.name,
    this.imageUrl,
    this.isSpeaking = false,
  });

  final String name;
  final String? imageUrl;
  final bool isSpeaking;
}

class _CameraOffStyle {
  const _CameraOffStyle({
    required this.background,
    required this.accent,
    required this.dark,
  });

  final Color background;
  final Color accent;
  final bool dark;
}

/// WhatsApp-style camera-off tile: avatar, name, and a speaking indicator on
/// a theme-aware background (instead of a frozen last video frame).
class _CameraOffTile extends StatelessWidget {
  const _CameraOffTile({
    required this.identity,
    required this.style,
    this.compact = false,
    this.showName = true,
  });

  final _TileIdentity identity;
  final _CameraOffStyle style;
  final bool compact;

  /// Off when the tile already has a name pill.
  final bool showName;

  @override
  Widget build(BuildContext context) {
    final diameter = compact ? 56.0 : 104.0;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final name = identity.name.trim();
    final initial = isometrikInitials(name);
    final initialAvatar = ColoredBox(
      color: style.accent.withValues(alpha: style.dark ? 0.35 : 0.2),
      child: Center(
        child: Text(
          initial,
          style: TextStyle(
            color: style.dark ? Colors.white : style.accent,
            fontSize: diameter * 0.4,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
    final url = identity.imageUrl?.trim() ?? '';
    return ColoredBox(
      color: style.background,
      child: Center(
        child: SingleChildScrollView(
          physics: const NeverScrollableScrollPhysics(),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              SizedBox.square(
                dimension: diameter,
                child: ClipOval(
                  child: url.isEmpty
                      ? initialAvatar
                      : Image(
                          // Decode at display size, not the full photo.
                          image: ResizeImage(
                            NetworkImage(url),
                            width: (diameter * dpr).round(),
                            policy: ResizeImagePolicy.fit,
                          ),
                          fit: BoxFit.cover,
                          errorBuilder: (_, _, _) => initialAvatar,
                        ),
                ),
              ),
              // Fixed height so the name doesn't jump when speaking toggles.
              SizedBox(
                height: compact ? 18 : 26,
                child: identity.isSpeaking
                    ? Icon(
                        Icons.graphic_eq_rounded,
                        color: style.accent,
                        size: compact ? 16 : 24,
                      )
                    : null,
              ),
              if (!compact && showName)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Text(
                    name,
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: IsometrikCallThemeScope.of(
                      context,
                    ).resolvedTitleStyle.copyWith(color: style.accent),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

enum _PipCorner { topLeft, topRight, bottomLeft, bottomRight }

class _VideoTile extends StatelessWidget {
  const _VideoTile({
    required this.label,
    required this.track,
    required this.name,
    this.imageUrl,
    this.borderRadius = 14,
    this.showLabelPill = true,
    this.ignoreVideoGestures = false,
    this.identity,
    this.offStyle,
    this.compact = false,
  });

  final String label;
  final VideoTrack? track;

  /// Shown as photo (if [imageUrl] loads) or initials when [track] is null.
  final String name;
  final String? imageUrl;
  final double borderRadius;
  final bool showLabelPill;
  final bool ignoreVideoGestures;

  /// With [offStyle], a missing / muted track shows [_CameraOffTile]
  /// instead of the [placeholder] text.
  final _TileIdentity? identity;
  final _CameraOffStyle? offStyle;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(borderRadius),
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          ColoredBox(color: IsometrikCallThemeScope.of(context).tileColor),
          if (track == null && identity != null && offStyle != null)
            _CameraOffTile(
              identity: identity!,
              style: offStyle!,
              compact: compact,
            )
          else if (track != null)
            IgnorePointer(
              // Prevent internal renderer from handling tap gestures
              // (some flutter_webrtc versions use taps for focus/exposure).
              ignoring: ignoreVideoGestures,
              child: VideoTrackRenderer(track!, fit: VideoViewFit.cover),
            )
          else
            LayoutBuilder(
              builder: (BuildContext context, BoxConstraints constraints) {
                final size = (constraints.biggest.shortestSide * 0.42).clamp(
                  32.0,
                  120.0,
                );
                return ColoredBox(
                  color: IsometrikCallThemeScope.of(context).tileColor,
                  child: Center(
                    child: _ProfileAvatar(
                      name: name,
                      imageUrl: imageUrl,
                      size: size,
                    ),
                  ),
                );
              },
            ),
          if (showLabelPill)
            Positioned(
              left: 8,
              right: 8,
              bottom: 8,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 12),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _IsometrikMinimizedCallOverlay {
  static final Map<String, _OverlayHandle> _handles =
      <String, _OverlayHandle>{};
  static final Set<String> _restoringMeetingIds = <String>{};

  static void show({
    required BuildContext context,
    required IsometrikCallController controller,
    required IsometrikCallPageConfig config,
  }) {
    if (_handles.containsKey(controller.meetingId)) return;
    if (controller.status == IsometrikCallStatus.ended) return;
    final overlay =
        Navigator.maybeOf(context, rootNavigator: true)?.overlay ??
        Navigator.maybeOf(context)?.overlay;
    if (overlay == null) return;
    final offset = ValueNotifier<Offset>(controller.minimizedWindowOffset);
    var isEntryActive = true;

    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (BuildContext overlayContext) {
        final mediaSize = MediaQuery.sizeOf(overlayContext);
        return ValueListenableBuilder<Offset>(
          valueListenable: offset,
          builder: (BuildContext context, Offset pos, Widget? child) {
            final constrained = _constrainOffset(
              pos,
              mediaSize,
              _kMinimizedWindowSize,
            );
            return Positioned(
              left: constrained.dx,
              top: constrained.dy,
              child: GestureDetector(
                onPanUpdate: (DragUpdateDetails details) {
                  if (!isEntryActive) return;
                  final next = _constrainOffset(
                    offset.value + details.delta,
                    mediaSize,
                    _kMinimizedWindowSize,
                  );
                  controller.setMinimizedWindowOffset(next);
                  offset.value = next;
                },
                onPanEnd: (_) {
                  if (!isEntryActive) return;
                  final snapped = _snapToNearestSide(
                    offset.value,
                    mediaSize,
                    _kMinimizedWindowSize,
                  );
                  controller.setMinimizedWindowOffset(snapped);
                  offset.value = snapped;
                },
                onTap: () {
                  if (_restoringMeetingIds.contains(controller.meetingId)) {
                    return;
                  }
                  _restoringMeetingIds.add(controller.meetingId);
                  final restoreOffset = offset.value;
                  controller.setMinimizedWindowOffset(restoreOffset);
                  dismiss(controller.meetingId);
                  if (!_IsometrikCallViewRegistry.isVisible(
                        controller.meetingId,
                      ) &&
                      controller.status != IsometrikCallStatus.ended) {
                    controller.setMinimized(false);
                    IsometrikCallPage.show(
                      context,
                      controller: controller,
                      config: config,
                      animateFromMinimized: true,
                      minimizedOffset: restoreOffset,
                    ).whenComplete(() {
                      _restoringMeetingIds.remove(controller.meetingId);
                    });
                  } else {
                    _restoringMeetingIds.remove(controller.meetingId);
                  }
                },
                child: IsometrikCallThemeScope.wrap(
                  theme: config.resolvedTheme,
                  strings: config.resolvedStrings,
                  child: Material(
                    color: Colors.transparent,
                    child: _MinimizedCallWindow(
                      controller: controller,
                      config: config,
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );

    void onControllerChanged() {
      if (controller.status == IsometrikCallStatus.ended) {
        dismiss(controller.meetingId);
        config.onCallEnded?.call();
      }
    }

    controller.stateChanges.addListener(onControllerChanged);
    overlay.insert(entry);
    _handles[controller.meetingId] = _OverlayHandle(
      entry: entry,
      listener: onControllerChanged,
      controller: controller,
      offset: offset,
      deactivateEntry: () {
        isEntryActive = false;
      },
    );
  }

  static void dismiss(String meetingId) {
    final handle = _handles.remove(meetingId);
    if (handle == null) return;
    handle.deactivateEntry();
    handle.controller.stateChanges.removeListener(handle.listener);
    // Do not dispose immediately; pending gesture callbacks can still arrive
    // for this frame and would otherwise crash with "used after disposed".
    Future<void>.microtask(handle.offset.dispose);
    handle.entry.remove();
  }

  static Offset _constrainOffset(Offset value, Size canvas, Size box) {
    final dx = value.dx.clamp(
      8.0,
      (canvas.width - box.width - 8).clamp(8.0, canvas.width),
    );
    final dy = value.dy.clamp(
      40.0,
      (canvas.height - box.height - 8).clamp(40.0, canvas.height),
    );
    return Offset(dx.toDouble(), dy.toDouble());
  }

  static Offset _snapToNearestSide(Offset value, Size canvas, Size box) {
    final constrained = _constrainOffset(value, canvas, box);
    const left = 8.0;
    final right = (canvas.width - box.width - 8)
        .clamp(8.0, canvas.width)
        .toDouble();
    final leftDistance = (constrained.dx - left).abs();
    final rightDistance = (right - constrained.dx).abs();
    final dx = leftDistance <= rightDistance ? left : right;
    return Offset(dx, constrained.dy);
  }
}

class _OverlayHandle {
  _OverlayHandle({
    required this.entry,
    required this.listener,
    required this.controller,
    required this.offset,
    required this.deactivateEntry,
  });

  final OverlayEntry entry;
  final VoidCallback listener;
  final IsometrikCallController controller;
  final ValueNotifier<Offset> offset;
  final VoidCallback deactivateEntry;
}

/// Call pages mounted per meeting. A count, not a set: with
/// `pushReplacement` the new page mounts before the old one is disposed.
class _IsometrikCallViewRegistry {
  static final Map<String, int> _visible = <String, int>{};

  static void markVisible(String meetingId) =>
      _visible[meetingId] = (_visible[meetingId] ?? 0) + 1;

  static void markHidden(String meetingId) {
    final n = (_visible[meetingId] ?? 0) - 1;
    if (n > 0) {
      _visible[meetingId] = n;
    } else {
      _visible.remove(meetingId);
    }
  }

  static bool isVisible(String meetingId) => _visible.containsKey(meetingId);
}

class _MinimizedCallWindow extends StatefulWidget {
  const _MinimizedCallWindow({required this.controller, required this.config});

  final IsometrikCallController controller;
  final IsometrikCallPageConfig config;

  @override
  State<_MinimizedCallWindow> createState() => _MinimizedCallWindowState();
}

class _MinimizedCallWindowState extends State<_MinimizedCallWindow>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.stateChanges.addListener(_onControllerChanged);
  }

  @override
  void didUpdateWidget(covariant _MinimizedCallWindow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.stateChanges.removeListener(_onControllerChanged);
      widget.controller.stateChanges.addListener(_onControllerChanged);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.stateChanges.removeListener(_onControllerChanged);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    // Mirrors full-screen [IsometrikCallPage]: PiP has no route lifecycle when
    // returning from lock screen / background — refresh WebRTC ↔ CallKit audio.
    if (state == AppLifecycleState.resumed) {
      unawaited(widget.controller.refreshIosAudioAfterAppForegrounded());
    }
  }

  void _onControllerChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final room = controller.liveKit.currentRoom;
    final localTrack = room == null
        ? null
        : _firstParticipantTrack(room.localParticipant?.videoTrackPublications);
    final selfInitial = _resolveSelfInitial(room?.localParticipant);
    final remoteParticipants =
        room?.remoteParticipants.values.toList() ?? <RemoteParticipant>[];
    final primaryRemoteTrack =
        controller.remoteScreenShare?.track ??
        (remoteParticipants.isEmpty
            ? null
            : _firstParticipantTrack(
                remoteParticipants.first.videoTrackPublications,
              ));
    final remoteProfiles = <IsometrikParticipantProfile>[
      for (var i = 0; i < remoteParticipants.length; i++)
        _resolveRemoteParticipant(
          remoteParticipants[i],
          ctrl: controller,
          cfg: widget.config,
          fallbackIndex: i + 1,
        ),
    ];
    final remoteCount = remoteProfiles.length;
    final isOneToOneMini = remoteCount <= 1;
    // Peer name/photo describe the group in a group call — use the
    // participant once one has joined.
    final singleRemote = controller.isMultiParty && remoteCount == 1
        ? remoteProfiles.first
        : IsometrikParticipantProfile(
            name: remoteCount == 0 || controller.peerName.trim().isNotEmpty
                ? controller.peerName
                : remoteProfiles.first.name,
            imageUrl: controller.peerImageUrl,
          );

    return Container(
      width: _kMinimizedWindowSize.width,
      height: _kMinimizedWindowSize.height,
      decoration: BoxDecoration(
        color:
            IsometrikCallThemeScope.of(
              context,
            ).backgroundGradient.firstOrNull ??
            widget.config.backgroundColor,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
        boxShadow: const <BoxShadow>[
          BoxShadow(
            color: Colors.black54,
            blurRadius: 14,
            offset: Offset(0, 6),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: isOneToOneMini ? EdgeInsets.zero : const EdgeInsets.all(6),
          child: switch (remoteCount) {
            0 || 1 => _buildOneToOneLayout(
              remoteName: singleRemote.name,
              remoteImageUrl: singleRemote.imageUrl,
              remoteTrack: primaryRemoteTrack,
              localTrack: localTrack,
              selfInitial: selfInitial,
            ),
            _ => _buildGridRemoteLayout(
              remoteProfiles,
              localTrack: localTrack,
              selfInitial: selfInitial,
            ),
          },
        ),
      ),
    );
  }

  /// One-to-one minimized view: full remote feed + small self camera overlay.
  Widget _buildOneToOneLayout({
    required String remoteName,
    required String? remoteImageUrl,
    required VideoTrack? remoteTrack,
    required VideoTrack? localTrack,
    required String selfInitial,
  }) {
    return Stack(
      children: <Widget>[
        Positioned.fill(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: remoteTrack != null
                ? VideoTrackRenderer(remoteTrack, fit: VideoViewFit.cover)
                : _MiniProfileTile(
                    name: remoteName,
                    imageUrl: remoteImageUrl,
                    emphasize: true,
                  ),
          ),
        ),
        Positioned(
          right: 6,
          bottom: 6,
          child: _MiniSelfPreview(
            localTrack: localTrack,
            selfInitial: selfInitial,
          ),
        ),
        Positioned(
          left: 6,
          bottom: 6,
          right: 46,
          child: _MiniStatusText(controller: widget.controller),
        ),
      ],
    );
  }

  /// More than two remotes: compact 2-column grid + small self camera preview.
  Widget _buildGridRemoteLayout(
    List<IsometrikParticipantProfile> remotes, {
    required VideoTrack? localTrack,
    required String selfInitial,
  }) {
    final totalRemote = remotes.length;
    final visibleCount = math.min(totalRemote, 4);
    final hiddenCount = math.max(0, totalRemote - visibleCount);

    return Stack(
      children: <Widget>[
        Positioned.fill(
          child: Padding(
            padding: const EdgeInsets.only(right: 2, bottom: 2),
            child: GridView.builder(
              physics: const NeverScrollableScrollPhysics(),
              itemCount: visibleCount,
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                crossAxisSpacing: 4,
                mainAxisSpacing: 4,
                childAspectRatio: 1.06,
              ),
              itemBuilder: (BuildContext context, int index) {
                final isOverflowCell =
                    index == visibleCount - 1 && hiddenCount > 0;
                return _MiniProfileTile(
                  name: remotes[index].name,
                  imageUrl: remotes[index].imageUrl,
                  compact: true,
                  extraCount: isOverflowCell ? hiddenCount : 0,
                );
              },
            ),
          ),
        ),
        Positioned(
          right: 4,
          bottom: 4,
          child: _MiniSelfPreview(
            localTrack: localTrack,
            selfInitial: selfInitial,
          ),
        ),
      ],
    );
  }

  static String _displayNameForParticipant(
    RemoteParticipant participant, {
    required String fallback,
  }) {
    final dynamic p = participant;
    final rawName = (p.name as String?)?.trim() ?? '';
    final rawMetadata = (p.metadata as String?)?.trim() ?? '';
    final rawIdentity = participant.identity.trim();

    final candidates = <String>[
      _normalizedHumanToken(rawName),
      _nameFromMetadata(rawMetadata),
      _normalizedHumanToken(rawIdentity),
    ];
    for (final candidate in candidates) {
      if (candidate.isNotEmpty && !_looksLikeId(candidate)) {
        return candidate;
      }
    }
    return fallback;
  }

  static String _nameFromMetadata(String metadataRaw) {
    if (metadataRaw.isEmpty) return '';
    try {
      final decoded = jsonDecode(metadataRaw);
      if (decoded is Map<String, dynamic>) {
        const preferredKeys = <String>[
          'name',
          'userName',
          'username',
          'displayName',
          'memberName',
        ];
        for (final key in preferredKeys) {
          final value = (decoded[key] as String?)?.trim() ?? '';
          final normalized = _normalizedHumanToken(value);
          if (normalized.isNotEmpty && !_looksLikeId(normalized)) {
            return normalized;
          }
        }
      }
    } catch (_) {
      // Ignore malformed participant metadata.
    }
    return '';
  }

  static String _normalizedHumanToken(String raw) {
    var value = raw.trim();
    if (value.isEmpty) return '';

    if (value.contains('@')) {
      value = value.split('@').first.trim();
    }

    final parts = value
        .split(RegExp(r'[|,:;/\\]'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    for (final part in parts) {
      if (!_looksLikeId(part)) return part;
    }
    return value;
  }

  static bool _looksLikeId(String value) {
    final v = value.trim();
    if (v.isEmpty) return true;
    final uuidPattern = RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
      caseSensitive: false,
    );
    if (uuidPattern.hasMatch(v)) return true;
    final longIdPattern = RegExp(r'^[a-z0-9_-]{12,}$', caseSensitive: false);
    if (longIdPattern.hasMatch(v)) return true;
    final digitsOnlyPattern = RegExp(r'^\d{8,}$');
    if (digitsOnlyPattern.hasMatch(v)) return true;
    return false;
  }

  static VideoTrack? _firstParticipantTrack(
    Iterable<TrackPublication<Track>>? publications,
  ) {
    if (publications == null) return null;
    for (final publication in publications) {
      // Camera tiles only. A muted camera would render a frozen frame,
      // so treat it as camera-off and let the tile show the avatar.
      if (publication.isScreenShare || publication.muted) continue;
      final track = publication.track;
      if (track is VideoTrack) return track;
    }
    return null;
  }

  static String _resolveSelfInitial(LocalParticipant? participant) {
    final name = _resolveSelfName(participant);
    return name.isEmpty ? 'U' : isometrikInitials(name);
  }

  static String _resolveSelfName(LocalParticipant? participant) {
    if (participant == null) return '';
    final dynamic p = participant;
    final rawName = (p.name as String?)?.trim() ?? '';
    final rawMetadata = (p.metadata as String?)?.trim() ?? '';
    final rawIdentity = participant.identity.trim();
    final candidates = <String>[
      _normalizedHumanToken(rawName),
      _nameFromMetadata(rawMetadata),
      _normalizedHumanToken(rawIdentity),
    ];
    for (final candidate in candidates) {
      if (candidate.isNotEmpty && !_looksLikeId(candidate)) {
        return candidate;
      }
    }
    return '';
  }
}

/// Name + photo for a remote participant, by LiveKit identity (user id).
///
/// Order: host [IsometrikCallPageConfig.participantResolver] → the meeting
/// `members` entry with that id → the LiveKit display name ("User N" when it
/// only has ids). Photos go through [IsometrikCallPageConfig.resolveImageUrl].
///
/// **Reuse:** every remote tile, the header, the presenter label and the
/// minimized window — so they always agree.
IsometrikParticipantProfile _resolveRemoteParticipant(
  RemoteParticipant participant, {
  required IsometrikCallController ctrl,
  required IsometrikCallPageConfig cfg,
  required int fallbackIndex,
}) => _resolveProfileByIdentity(
  participant.identity,
  ctrl: ctrl,
  cfg: cfg,
  fallbackName: () => _MinimizedCallWindowState._displayNameForParticipant(
    participant,
    fallback: cfg.resolvedStrings.participantFallbackName(fallbackIndex),
  ),
);

/// [_resolveRemoteParticipant] by user id alone — also works for someone who
/// already left the room (join / leave toasts).
IsometrikParticipantProfile _resolveProfileByIdentity(
  String identity, {
  required IsometrikCallController ctrl,
  required IsometrikCallPageConfig cfg,
  required String Function() fallbackName,
}) {
  final ids = _identityCandidates(identity);

  IsometrikParticipantProfile? fromHost;
  final resolver = cfg.participantResolver;
  if (resolver != null) {
    for (final id in ids) {
      fromHost = resolver(id);
      if (fromHost != null) break;
    }
  }

  IsometrikCallMember? member;
  for (final m in ctrl.allMembers) {
    final mid = m.memberId?.trim() ?? '';
    final ident = m.memberIdentifier?.trim() ?? '';
    if ((mid.isNotEmpty && ids.contains(mid)) ||
        (ident.isNotEmpty && ids.contains(ident))) {
      member = m;
      break;
    }
  }

  String? image(String? raw) {
    final value = raw?.trim() ?? '';
    if (value.isEmpty) return null;
    final convert = cfg.resolveImageUrl;
    final resolved = (convert == null ? value : convert(value))?.trim() ?? '';
    return resolved.isEmpty ? null : resolved;
  }

  final hostName = fromHost?.name.trim() ?? '';
  final memberName = member?.memberName?.trim() ?? '';
  final name = hostName.isNotEmpty
      ? hostName
      : memberName.isNotEmpty
      ? memberName
      : fallbackName();
  return IsometrikParticipantProfile(
    name: name,
    imageUrl: image(fromHost?.imageUrl) ?? image(member?.memberProfileImageUrl),
  );
}

/// The identity itself, then its parts when it is composite
/// (e.g. `userId|deviceId`, `userId_deviceId`).
List<String> _identityCandidates(String identity) {
  final trimmed = identity.trim();
  final out = <String>[if (trimmed.isNotEmpty) trimmed];
  for (final part in trimmed.split(RegExp(r'[|,:;/\\_@]'))) {
    final p = part.trim();
    if (p.isNotEmpty && !out.contains(p)) out.add(p);
  }
  return out;
}

class _MiniProfileTile extends StatelessWidget {
  const _MiniProfileTile({
    required this.name,
    this.imageUrl,
    this.emphasize = false,
    this.extraCount = 0,
    this.compact = false,
  });

  final String name;
  final String? imageUrl;
  final bool emphasize;
  final int extraCount;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = IsometrikCallThemeScope.of(context);
    final bg = theme.avatarColorFor(name);
    final double avatarRadius;
    final double letterSize;
    if (compact) {
      avatarRadius = 10;
      letterSize = 11;
    } else if (emphasize) {
      avatarRadius = 26;
      letterSize = 18;
    } else {
      avatarRadius = 22;
      letterSize = 15;
    }
    final borderRadius = compact ? 8.0 : 10.0;

    return Container(
      decoration: BoxDecoration(
        color: theme.tileColor,
        borderRadius: BorderRadius.circular(borderRadius),
        border: Border.all(color: Colors.white10),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          Center(
            child: _hasImage(imageUrl)
                ? _ProfileAvatar(
                    name: name,
                    imageUrl: imageUrl,
                    size: avatarRadius * 2,
                  )
                : CircleAvatar(
                    radius: avatarRadius,
                    backgroundColor: bg,
                    child: Text(
                      isometrikInitials(name),
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: letterSize,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
          ),
          if (extraCount > 0)
            compact
                ? Positioned(
                    right: 3,
                    bottom: 3,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.72),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: Colors.white24),
                      ),
                      child: Text(
                        '+$extraCount',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 9,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  )
                : Positioned.fill(
                    child: Container(
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.52),
                        borderRadius: BorderRadius.circular(borderRadius),
                      ),
                      alignment: Alignment.center,
                      child: Text(
                        '+$extraCount',
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
        ],
      ),
    );
  }
}

bool _hasImage(String? url) => url != null && url.trim().isNotEmpty;

/// Circular profile avatar: the host-app photo when [imageUrl] is set and
/// loads, otherwise the name's initials on a name-seeded colour (the same
/// palette as the minimized window). While the photo loads, or if it fails,
/// the initials stay visible. Falls back to a person icon when [name] is empty.
class _ProfileAvatar extends StatelessWidget {
  const _ProfileAvatar({required this.name, this.imageUrl, this.size = 100});

  final String name;
  final String? imageUrl;
  final double size;

  @override
  Widget build(BuildContext context) {
    // Person icon (not '?') when there is no name at all.
    final theme = IsometrikCallThemeScope.of(context);
    final initials = name.trim().isEmpty ? '' : isometrikInitials(name);
    final url = imageUrl?.trim() ?? '';
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: Colors.white10, width: 1.2),
      ),
      child: CircleAvatar(
        radius: size / 2,
        backgroundColor: theme.avatarColorFor(name),
        // Decode at display size, not the full photo.
        foregroundImage: url.isEmpty
            ? null
            : ResizeImage(
                NetworkImage(url),
                width: (size * dpr).round(),
                policy: ResizeImagePolicy.fit,
              ),
        // Keep initials on error instead of throwing.
        onForegroundImageError: url.isEmpty ? null : (_, _) {},
        child: initials.isEmpty
            ? Icon(
                Icons.person_rounded,
                size: size * 0.6,
                color: theme.secondaryTextColor,
              )
            : Text(
                initials,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: size * 0.38,
                  fontWeight: FontWeight.w600,
                  fontFamily: theme.fontFamily,
                ),
              ),
      ),
    );
  }
}

class _MiniSelfPreview extends StatelessWidget {
  const _MiniSelfPreview({required this.localTrack, required this.selfInitial});

  final VideoTrack? localTrack;
  final String selfInitial;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 34,
      height: 50,
      decoration: BoxDecoration(
        color: IsometrikCallThemeScope.of(context).tileColor,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          if (localTrack != null)
            VideoTrackRenderer(localTrack!, fit: VideoViewFit.cover)
          else
            Container(
              color: Colors.white10,
              child: Center(
                child: CircleAvatar(
                  radius: 11,
                  backgroundColor: IsometrikCallThemeScope.of(
                    context,
                  ).avatarColorFor(selfInitial),
                  child: Text(
                    selfInitial,
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _TopOverlayIconButton extends StatelessWidget {
  const _TopOverlayIconButton({
    required this.icon,
    required this.onTap,
    this.semanticLabel,
  });

  final IconData icon;
  final VoidCallback onTap;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final theme = IsometrikCallThemeScope.of(context);
    return Semantics(
      button: true,
      label: semanticLabel,
      child: Material(
        color: theme.scrimColor,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(11),
            child: Icon(icon, color: theme.onSurfaceColor, size: 20),
          ),
        ),
      ),
    );
  }
}

class _VideoOverlayActionButton extends StatelessWidget {
  const _VideoOverlayActionButton({
    required this.icon,
    required this.onTap,
    this.enabled = true,
    this.semanticLabel,
  });

  final IconData icon;
  final VoidCallback onTap;
  final bool enabled;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final material = Material(
      color: enabled
          ? Colors.black.withValues(alpha: 0.5)
          : Colors.black.withValues(alpha: 0.26),
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: enabled ? onTap : null,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Icon(
            icon,
            color: enabled ? Colors.white : Colors.white54,
            size: 20,
          ),
        ),
      ),
    );
    return Semantics(
      button: true,
      enabled: enabled,
      label:
          semanticLabel ??
          IsometrikCallThemeScope.stringsOf(context).flipCamera,
      child: material,
    );
  }
}

/// Animated pulsing ring around the avatar during calling/ringing states.
class _PulsingRing extends StatefulWidget {
  const _PulsingRing({required this.diameter, required this.color});

  final double diameter;
  final Color color;

  @override
  State<_PulsingRing> createState() => _PulsingRingState();
}

class _PulsingRingState extends State<_PulsingRing>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim;

  @override
  void initState() {
    super.initState();
    _anim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1500),
    )..repeat();
  }

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _anim,
      builder: (BuildContext context, Widget? child) {
        final scale = 1.0 + _anim.value * 0.25;
        final opacity = 1.0 - _anim.value;
        return Transform.scale(
          scale: scale,
          child: Opacity(
            opacity: opacity.clamp(0.0, 1.0),
            child: Container(
              width: widget.diameter,
              height: widget.diameter,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: widget.color, width: 2),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Status / timer in the minimized window; only this text ticks.
class _MiniStatusText extends StatelessWidget {
  const _MiniStatusText({required this.controller});

  final IsometrikCallController controller;

  @override
  Widget build(BuildContext context) {
    final theme = IsometrikCallThemeScope.of(context);
    final style = theme.resolvedStatusStyle.copyWith(
      fontSize: 10,
      fontWeight: FontWeight.w500,
    );
    if (controller.status != IsometrikCallStatus.connected ||
        controller.isReconnecting) {
      final strings = IsometrikCallThemeScope.stringsOf(context);
      return Text(
        controller.isReconnecting
            ? strings.reconnecting
            : _statusLabel(controller.status, strings),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      );
    }
    return ValueListenableBuilder<Duration>(
      valueListenable: controller.callDuration,
      builder: (BuildContext context, Duration d, Widget? _) => Text(
        IsometrikCallController.formatDuration(d),
        maxLines: 1,
        style: style,
      ),
    );
  }
}
