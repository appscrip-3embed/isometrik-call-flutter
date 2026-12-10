import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:livekit_client/livekit_client.dart';

import '../api/isometrik_api_error.dart';
import '../models/models.dart';
import 'initials.dart';
import 'isometrik_call_controller.dart';

part 'add_people_sheet.dart';
part 'audio_route_menu.dart';
part 'call_controls_bar.dart';
part 'participants_sheet.dart';

const Size _kMinimizedWindowSize = Size(124, 176);

/// Configuration for customising the SDK's default [IsometrikCallPage].
///
/// Every property is optional — sensible defaults are applied.  Host apps
/// can override individual sections (header, avatar, controls) via builder
/// callbacks while keeping the rest of the default UI.
class IsometrikCallPageConfig {
  const IsometrikCallPageConfig({
    this.backgroundColor = Colors.black,
    this.showEncryptionLabel = true,
    this.encryptionLabelText = 'End-to-end encrypted',
    this.showVideoUpgradeButton = true,
    this.showScreenShareButton = true,
    this.localDisplayName,
    this.localAvatarUrl,
    this.cameraOffBackgroundColor,
    this.cameraOffAccentColor,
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
  });

  final Color backgroundColor;

  /// Show the "End-to-end encrypted" label in the header.
  final bool showEncryptionLabel;
  final String encryptionLabelText;

  /// Show the "Request video call" button when audio-only and connected.
  final bool showVideoUpgradeButton;

  /// Show the screen-share button in the default control bar (Android / iOS).
  ///
  /// iOS also needs a Broadcast Upload Extension in the host app — see
  /// INTEGRATION.md "Screen sharing".
  final bool showScreenShareButton;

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

  /// Show the raw meetingId below the peer name (debug / diagnostics).
  final bool showMeetingIdDebug;

  /// Auto-pop this route after the call ends.
  final bool autoPopOnEnded;
  final Duration autoPopDelay;

  /// Replace the default header row. Return `null` to fall back to default.
  final Widget Function(BuildContext context, IsometrikCallController ctrl)?
  headerBuilder;

  /// Replace the default avatar circle. Return `null` to fall back to default.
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

  final TextStyle? statusTextStyle;
  final TextStyle? peerNameTextStyle;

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
    with WidgetsBindingObserver {
  bool _endedPopScheduled = false;
  bool _allowNextPop = false;
  bool _showLocalInFullscreen = false;
  Offset? _pipOffset;
  bool _isDraggingPip = false;
  Size? _lastPipCanvasSize;
  _PipCorner _pipCorner = _PipCorner.bottomRight;
  bool _incomingBlurRevealed = false;
  final GlobalKey _audioButtonKey = GlobalKey();

  static const Size _pipSize = Size(122, 178);
  static const EdgeInsets _pipEdgePadding = EdgeInsets.fromLTRB(
    18,
    96,
    18,
    156,
  );

  IsometrikCallController get _ctrl => widget.controller;
  IsometrikCallPageConfig get _cfg => widget.config;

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

  Future<void> initLocalCamera() async {
    // Only create a preview track if not yet connected to a LiveKit room.
    if (_ctrl.liveKit.currentRoom != null) return;
    final track = await LocalVideoTrack.createCameraTrack();
    if (!mounted) {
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
        debugPrint(
          'IsometrikCallPage action${label != null ? ' [$label]' : ''} failed: $error',
        );
      }),
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _IsometrikCallViewRegistry.markVisible(_ctrl.meetingId);
    _ctrl.addListener(_onControllerChanged);
    unawaited(_requestPermissionsOnPageOpen());
    initLocalCamera();
    // CallKit end while app was backgrounded can open this route already in `ended` state.
    if (_ctrl.status == IsometrikCallStatus.ended) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _scheduleAutoPopIfEnded();
      });
    }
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
    _ctrl.removeListener(_onControllerChanged);
    _disposeLocalPreviewTrack();
    super.dispose();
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
    if (_localPreviewTrack != null && _ctrl.liveKit.currentRoom != null) {
      _disposeLocalPreviewTrack();
    }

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
    final minimized = await _minimizeCallView();
    return !minimized;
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
    final videoReq = _ctrl.videoUpgradeRequest;
    final isEnded = _ctrl.status == IsometrikCallStatus.ended;
    final permissionBlocked = _ctrl.hasMissingPermissions;
    final remoteShare = _ctrl.remoteScreenShare;
    // A remote screen share is shown even in audio calls.
    final showVideoLayout = _ctrl.hasVideo || remoteShare != null;
    // && _ctrl.hasAnyVideoStreaming;
    final mediaPadding = MediaQuery.paddingOf(context);
    final topInset = mediaPadding.top;
    final bottomInset = mediaPadding.bottom;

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
                child: remoteShare != null
                    ? _buildScreenShareBody(
                        key: const ValueKey('screen_share_layout'),
                        share: remoteShare,
                        bottomInset: bottomInset,
                      )
                    : showVideoLayout
                    ? _buildVideoCallBody(key: const ValueKey('video_layout'))
                    : _buildAudioCallBody(key: const ValueKey('audio_layout')),
              ),
            ),
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: <Color>[
                        Colors.black.withValues(alpha: 0.45),
                        Colors.transparent,
                        Colors.black.withValues(alpha: 0.52),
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
              left: 12,
              right: 12,
              child: _buildTopSection(showVideoLayout: showVideoLayout),
            ),
            Positioned(
              top: topInset + 14,
              left: 14,
              child: _TopOverlayIconButton(
                icon: Icons.close_fullscreen_rounded,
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
                  onTap: _openParticipants,
                ),
              ),
            if (permissionBlocked)
              Positioned(
                top: 122,
                left: 12,
                right: 12,
                child: _buildPermissionFallbackCard(),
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
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: _buildVideoUpgradeBanner(videoReq),
                      ),
                    ),
              ),
            // if (_cfg.showVideoUpgradeButton &&
            //     !_ctrl.hasVideo &&
            //     _ctrl.status == IsometrikCallStatus.connected &&
            //     videoReq == null &&
            //     !permissionBlocked)
            //   Positioned(
            //     left: 24,
            //     right: 24,
            //     bottom: 138,
            //     child: _buildVideoUpgradeRequestButton(),
            //   ),
            if (_ctrl.isScreenSharing && !isEnded)
              Positioned(
                left: 12,
                right: 12,
                bottom: bottomInset + 112,
                child: _buildLocalScreenShareBanner(),
              ),
            Positioned(
              left: 12,
              right: 12,
              bottom: bottomInset + 28,
              child:
                  _cfg.controlsBuilder?.call(context, _ctrl) ??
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
                      backgroundColor: _cfg.unblurButtonBackgroundColor,
                      foregroundColor: _cfg.unblurButtonForegroundColor,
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

  Widget _buildAudioCallBody({Key? key}) {
    return Container(
      key: key,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[
            const Color(0xFF05070D),
            const Color(0xFF0D1019),
            const Color(0xFF141A23),
          ],
        ),
      ),
      child: Stack(
        children: <Widget>[
          Positioned.fill(
            child: Opacity(
              opacity: 0.08,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: RadialGradient(
                    center: Alignment.topRight,
                    radius: 1.2,
                    colors: <Color>[
                      Colors.white.withValues(alpha: 0.24),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
          ),
          Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  _cfg.avatarBuilder?.call(context, _ctrl) ??
                      _buildDefaultAvatar(),
                  if (_ctrl.isMultiParty) _buildAudioParticipants(),
                  // if (_cfg.showMeetingIdDebug) ...<Widget>[
                  //   const SizedBox(height: 14),
                  //   Text(
                  //     _ctrl.meetingId,
                  //     textAlign: TextAlign.center,
                  //     style: const TextStyle(color: Colors.white30, fontSize: 11),
                  //   ),
                  // ],
                ],
              ),
            ),
          ),
        ],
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
    if (remoteTiles.length <= 1) {
      return _buildOneToOneVideoBody(
        key: key,
        remoteTile: remoteTiles.isEmpty ? null : remoteTiles.first,
        localTrack: localTrack,
      );
    }

    return _buildGroupVideoBody(
      key: key,
      remoteTiles: remoteTiles,
      localTrack: localTrack,
    );
  }

  Widget _buildCallingUI(VideoTrack? localTrack) {
    return Stack(
      fit: StackFit.expand, // ← ensures Stack fills its parent
      children: [
        //  Use VideoViewFit.cover directly — no FittedBox wrapper needed
        Positioned.fill(
          child: localTrack != null
              ? VideoTrackRenderer(localTrack, fit: VideoViewFit.cover)
              : Container(color: Colors.black),
        ),
        if (localTrack == null) _buildDefaultAvatar(),

        /// 🌫 Overlay
        Positioned.fill(
          child: Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Colors.black.withValues(alpha: 0.4),
                  Colors.transparent,
                  Colors.black.withValues(alpha: 0.5),
                ],
              ),
            ),
          ),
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

  Widget _buildGroupVideoBody({
    Key? key,
    required List<_ParticipantVideoTileData> remoteTiles,
    required VideoTrack? localTrack,
  }) {
    final canFlipCamera =
        _ctrl.status != IsometrikCallStatus.ended &&
        !_ctrl.hasMissingPermissions &&
        _ctrl.isLocalVideoEnabled;
    final tiles = <_ParticipantVideoTileData>[
      ...remoteTiles,
      _ParticipantVideoTileData(
        label: '',
        track: localTrack,
        name: _selfName,
        identity: _localIdentity,
      ),
    ];
    final offStyle = _cameraOffStyle(context);
    return LayoutBuilder(
      key: key,
      builder: (BuildContext context, BoxConstraints constraints) {
        final participantCount = tiles.length;
        final spacing = 6.0;
        const tileRadius = 10.0;
        Widget buildParticipantTile(int index) {
          final tile = tiles[index];
          final isLocalTile = index == tiles.length - 1;
          return DecoratedBox(
            decoration: BoxDecoration(
              color: Colors.black,
              borderRadius: BorderRadius.circular(tileRadius),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(tileRadius),
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  _VideoTile(
                    label: tile.label,
                    track: tile.track,
                    name: tile.name,
                    imageUrl: tile.imageUrl,
                    borderRadius: tileRadius,
                    // WhatsApp-like group layout: no name pill overlays on tiles.
                    showLabelPill: false,
                    identity: tile.identity,
                    offStyle: offStyle,
                    compact: participantCount > 4,
                  ),
                  if (isLocalTile)
                    Positioned(
                      top: 6,
                      right: 6,
                      child: _VideoOverlayActionButton(
                        icon: Icons.cameraswitch_rounded,
                        enabled: canFlipCamera,
                        onTap: () => _runAction(
                          _ctrl.flipCamera,
                          label: 'flip_camera_overlay_group',
                        ),
                      ),
                    ),
                ],
              ),
            ),
          );
        }

        if (participantCount == 1) {
          return buildParticipantTile(0);
        }

        if (participantCount == 2) {
          return Column(
            children: <Widget>[
              Expanded(child: buildParticipantTile(0)),
              SizedBox(height: spacing),
              Expanded(child: buildParticipantTile(1)),
            ],
          );
        }

        if (participantCount == 3) {
          return Column(
            children: <Widget>[
              Expanded(
                child: Row(
                  children: <Widget>[
                    Expanded(child: buildParticipantTile(0)),
                    SizedBox(width: spacing),
                    Expanded(child: buildParticipantTile(1)),
                  ],
                ),
              ),
              SizedBox(height: spacing),
              Expanded(child: buildParticipantTile(2)),
            ],
          );
        }

        if (participantCount == 4) {
          return Column(
            children: <Widget>[
              Expanded(
                child: Row(
                  children: <Widget>[
                    Expanded(child: buildParticipantTile(0)),
                    SizedBox(width: spacing),
                    Expanded(child: buildParticipantTile(1)),
                  ],
                ),
              ),
              SizedBox(height: spacing),
              Expanded(
                child: Row(
                  children: <Widget>[
                    Expanded(child: buildParticipantTile(2)),
                    SizedBox(width: spacing),
                    Expanded(child: buildParticipantTile(3)),
                  ],
                ),
              ),
            ],
          );
        }

        return GridView.builder(
          itemCount: tiles.length,
          physics: const BouncingScrollPhysics(),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            // Keep WhatsApp-like group grid with two columns for all larger rooms.
            crossAxisCount: 2,
            mainAxisSpacing: spacing,
            crossAxisSpacing: spacing,
            childAspectRatio: 0.82,
          ),
          itemBuilder: (BuildContext context, int index) =>
              buildParticipantTile(index),
        );
      },
    );
  }

  /// Audio group call: who has joined, as photo / initials + name,
  /// under the group avatar. Empty until someone joins.
  Widget _buildAudioParticipants() {
    final remotes =
        _ctrl.liveKit.currentRoom?.remoteParticipants.values.toList() ??
        <RemoteParticipant>[];
    if (remotes.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 40),
      child: Wrap(
        alignment: WrapAlignment.center,
        spacing: 16,
        runSpacing: 16,
        children: <Widget>[
          for (var i = 0; i < remotes.length; i++)
            Builder(
              builder: (BuildContext context) {
                final profile = _profileFor(remotes[i], i + 1);
                return SizedBox(
                  width: 64,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      _ProfileAvatar(
                        name: profile.name,
                        imageUrl: profile.imageUrl,
                        size: 52,
                      ),
                      const SizedBox(height: 6),
                      Text(
                        profile.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
        ],
      ),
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
          if (showPulse) _PulsingRing(diameter: 190),
          _ProfileAvatar(
            name: _ctrl.peerName,
            imageUrl: _ctrl.peerImageUrl,
            size: 100,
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

  Widget _buildVideoUpgradeBanner(IsometrikMeeting meeting) {
    return Center(
      child: Material(
        color: Colors.transparent,
        child: Container(
          width: 300,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '${meeting.senderName ?? 'Peer'} wants to switch to video',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.black87, fontSize: 15),
              ),
              const SizedBox(height: 16),

              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _ctrl.isPublishBusy
                        ? null
                        : _declineVideoUpgrade,
                    child: const Text(
                      'Cancel',
                      style: TextStyle(color: Colors.green),
                    ),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: _ctrl.isPublishBusy ? null : _acceptVideoUpgrade,
                    child: const Text(
                      'Switch',
                      style: TextStyle(color: Colors.green),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  // Widget _buildVideoUpgradeRequestButton() {
  //   return Material(
  //     color: Colors.black.withValues(alpha: 0.36),
  //     borderRadius: BorderRadius.circular(20),
  //     child: InkWell(
  //       borderRadius: BorderRadius.circular(20),
  //       onTap: _ctrl.isPublishBusy
  //           ? null
  //           : () => _runAction(
  //                 _ctrl.requestVideoUpgrade,
  //                 label: 'video_upgrade_request',
  //               ),
  //       child: Padding(
  //         padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
  //         child: Row(
  //           mainAxisSize: MainAxisSize.min,
  //           mainAxisAlignment: MainAxisAlignment.center,
  //           children: <Widget>[
  //             const Icon(Icons.videocam_rounded, color: Colors.white70, size: 18),
  //             const SizedBox(width: 8),
  //             Text(
  //               _ctrl.isPublishBusy ? 'Sending request...' : 'Switch to video call',
  //               style: const TextStyle(color: Colors.white70, fontSize: 13),
  //             ),
  //           ],
  //         ),
  //       ),
  //     ),
  //   );
  // }

  Widget _buildPermissionFallbackCard() {
    return Material(
      color: Colors.black.withValues(alpha: 0.45),
      borderRadius: BorderRadius.circular(14),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              _ctrl.permissionsMessage ??
                  'Required call permissions are missing.',
              style: const TextStyle(color: Colors.white, fontSize: 13),
            ),
            const SizedBox(height: 10),
            Row(
              children: <Widget>[
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => _runAction(
                      _ctrl.retryPermissionFlow,
                      label: 'permission_retry',
                    ),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white70,
                      side: const BorderSide(color: Colors.white24),
                    ),
                    child: const Text('Retry'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    onPressed: () => _runAction(() async {
                      await _ctrl.openPermissionSettings();
                    }, label: 'open_settings'),
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.orange,
                    ),
                    child: const Text('Open Settings'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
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
    final isDisabled = isEnded || permissionBlocked;
    final canToggleVideo = _ctrl.hasVideo;
    final shareDisabled =
        isDisabled ||
        _ctrl.isScreenShareBusy ||
        _ctrl.status != IsometrikCallStatus.connected ||
        _ctrl.liveKit.currentRoom == null;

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
        if (_cfg.showScreenShareButton && _ctrl.isScreenShareSupported)
          _CallControlItem(
            icon: _ctrl.isScreenSharing
                ? Icons.stop_screen_share_rounded
                : Icons.screen_share_rounded,
            isActive: _ctrl.isScreenSharing,
            isDisabled: shareDisabled,
            onTap: shareDisabled ? null : _toggleScreenShare,
            semanticLabel: 'Share screen',
          ),
        _CallControlItem(
          buttonKey: _audioButtonKey,
          icon: audioIcon,
          isActive: audioActive,
          isDisabled: isDisabled,
          onTap: isDisabled ? null : () => unawaited(_onAudioButtonTap()),
          semanticLabel: 'Audio output',
        ),
        _CallControlItem(
          icon: canToggleVideo && !_ctrl.isLocalVideoEnabled
              ? Icons.videocam_off_rounded
              : Icons.videocam_rounded,
          isActive: canToggleVideo && _ctrl.isLocalVideoEnabled,
          isDisabled: isDisabled,
          onTap: isDisabled
              ? null
              : () {
                  if (canToggleVideo) {
                    _runAction(
                      _ctrl.toggleLocalVideo,
                      label: 'toggle_local_video',
                    );
                  } else {
                    _runAction(
                      _ctrl.requestVideoUpgrade,
                      label: 'video_upgrade_request',
                    );
                  }
                },
          semanticLabel: 'Camera',
        ),
        _CallControlItem(
          // WhatsApp: always the slashed mic; filled white while muted.
          icon: Icons.mic_off_rounded,
          isActive: _ctrl.isMuted,
          isDisabled: isDisabled,
          onTap: isDisabled
              ? null
              : () => _runAction(_ctrl.toggleMute, label: 'toggle_mute'),
          semanticLabel: _ctrl.isMuted ? 'Unmute' : 'Mute',
        ),
        _CallControlItem(
          icon: Icons.call_end_rounded,
          isDanger: true,
          isDisabled: isEnded,
          onTap: isEnded
              ? null
              : () => _runAction(_ctrl.endCall, label: 'end_call'),
          semanticLabel: 'End call',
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
      name: name.isEmpty ? 'You' : name,
      imageUrl: _cfg.localAvatarUrl,
      isSpeaking: !_ctrl.isMuted && (local?.isSpeaking ?? false),
    );
  }

  _CameraOffStyle _cameraOffStyle(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    return _CameraOffStyle(
      background:
          _cfg.cameraOffBackgroundColor ??
          (dark ? const Color(0xFF1F2223) : const Color(0xFFF2F3F5)),
      accent: _cfg.cameraOffAccentColor ?? theme.colorScheme.primary,
      dark: dark,
    );
  }

  void _toggleScreenShare() {
    _runAction(() async {
      final message = await _ctrl.toggleScreenShare();
      if (message == null || !mounted) return;
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(message)));
    }, label: 'toggle_screen_share');
  }

  String _presenterName(RemoteParticipant participant) {
    final remotes = _ctrl.liveKit.currentRoom?.remoteParticipants.length ?? 0;
    // 1:1 — the host app already gave us a friendly peer name.
    if (_usesPeerForSingleRemote(remotes)) return _ctrl.peerName;
    return _profileFor(participant, 1).name;
  }

  /// Remote participant is presenting: shared screen fills the view (contain,
  /// so nothing is cropped) with the local camera as a small preview.
  Widget _buildScreenShareBody({
    Key? key,
    required ({RemoteParticipant participant, VideoTrack track}) share,
    required double bottomInset,
  }) {
    final room = _ctrl.liveKit.currentRoom;
    final localCamera = _ctrl.isLocalVideoEnabled
        ? _firstVideoTrack(room?.localParticipant)
        : null;
    final topInset = MediaQuery.paddingOf(context).top;
    return Stack(
      key: key,
      fit: StackFit.expand,
      children: <Widget>[
        const ColoredBox(color: Colors.black),
        Padding(
          padding: EdgeInsets.only(
            top: topInset + 96,
            bottom: bottomInset + 104,
          ),
          child: VideoTrackRenderer(
            share.track,
            key: ValueKey<String>('screen_${share.track.sid}'),
            fit: VideoViewFit.contain,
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
                color: Colors.black.withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: Colors.white24),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const Icon(
                    Icons.screen_share_rounded,
                    color: Colors.white,
                    size: 16,
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      '${_presenterName(share.participant)} is presenting',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (localCamera != null)
          Positioned(
            right: 16,
            bottom: bottomInset + 116,
            width: 96,
            height: 140,
            child: _VideoTile(
              label: 'You',
              track: localCamera,
              name: _selfName,
              borderRadius: 14,
              showLabelPill: false,
              ignoreVideoGestures: true,
            ),
          ),
      ],
    );
  }

  /// Shown on the sharer's device. We never render our own screen back
  /// (infinite mirror); just make the state obvious with a quick Stop.
  Widget _buildLocalScreenShareBanner() {
    return Center(
      child: Material(
        color: Colors.black.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(24),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const Icon(
                Icons.screen_share_rounded,
                color: Colors.greenAccent,
                size: 18,
              ),
              const SizedBox(width: 8),
              const Text(
                "You're sharing your screen",
                style: TextStyle(color: Colors.white, fontSize: 13),
              ),
              const SizedBox(width: 10),
              TextButton(
                onPressed: _ctrl.isScreenShareBusy ? null : _toggleScreenShare,
                style: TextButton.styleFrom(
                  backgroundColor: Colors.red,
                  foregroundColor: Colors.white,
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  shape: const StadiumBorder(),
                ),
                child: const Text('Stop'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTopSection({required bool showVideoLayout}) {
    final subtitleText = _topSubtitle(showVideoLayout: showVideoLayout);
    final chipText = _statusChipText(showVideoLayout: showVideoLayout);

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
      headerName = participantNames;
    }
    final showParticipantLine =
        !grownFromOneToOne &&
        participantNames.isNotEmpty &&
        participantNames != headerName;

    return Column(
      children: <Widget>[
        const SizedBox(height: 10),
        Text(
          headerName,
          textAlign: TextAlign.center,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.w600,
            fontSize: 15,
          ),
        ),
        if (showParticipantLine) ...<Widget>[
          const SizedBox(height: 2),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Text(
              participantNames,
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white60, fontSize: 12),
            ),
          ),
        ],
        const SizedBox(height: 4),
        if (subtitleText.isNotEmpty)
          Text(
            subtitleText,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 16,
              fontWeight: FontWeight.w400,
            ),
          )
        else
          const SizedBox(height: 22),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 200),
          child: chipText.isEmpty
              ? const SizedBox(height: 30, key: ValueKey('empty_status'))
              : Padding(
                  key: const ValueKey('status_chip'),
                  padding: const EdgeInsets.only(top: 8),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.3),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: Colors.white24),
                    ),
                    child: Text(
                      chipText,
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                ),
        ),
        if (showVideoLayout) const SizedBox(height: 4),
      ],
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

  String _durationLine() {
    if (_ctrl.status == IsometrikCallStatus.connected) {
      return _ctrl.statusText;
    }
    return '';
  }

  String _statusChipText({required bool showVideoLayout}) {
    if (!showVideoLayout) return '';
    if (_ctrl.status == IsometrikCallStatus.connected && _ctrl.isMuted) {
      return 'You are muted';
    }
    return '';
  }

  String _topSubtitle({required bool showVideoLayout}) {
    //  Keep existing connected behavior
    if (_ctrl.status == IsometrikCallStatus.connected) {
      return _durationLine();
    }

    //  For audio calls → keep existing logic
    if (!showVideoLayout) {
      return _statusLineForAudio();
    }

    //  NEW: Handle video call states (this was missing)
    return switch (_ctrl.status) {
      IsometrikCallStatus.calling => 'Calling...',
      IsometrikCallStatus.ringing => 'Ringing...',
      IsometrikCallStatus.connecting => 'Connecting...',
      IsometrikCallStatus.ended => 'Call ended',
      IsometrikCallStatus.connected => '', // already handled above
    };
  }

  String _statusLineForAudio() {
    return switch (_ctrl.status) {
      IsometrikCallStatus.calling => 'Calling...',
      IsometrikCallStatus.ringing => 'Ringing...',
      IsometrikCallStatus.connecting => 'Connecting...',
      IsometrikCallStatus.connected => _ctrl.statusText,
      IsometrikCallStatus.ended => 'Call ended',
    };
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
  });

  final _TileIdentity identity;
  final _CameraOffStyle style;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final diameter = compact ? 56.0 : 104.0;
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
                      : Image.network(
                          url,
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
              if (!compact)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Text(
                    name,
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: style.accent,
                      fontSize: 22,
                      fontWeight: FontWeight.w500,
                    ),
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
          Container(color: Colors.white10),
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
                  color: const Color(0xFF141A23),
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
                child: Material(
                  color: Colors.transparent,
                  child: _MinimizedCallWindow(
                    controller: controller,
                    config: config,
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

    controller.addListener(onControllerChanged);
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
    handle.controller.removeListener(handle.listener);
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

class _IsometrikCallViewRegistry {
  static final Set<String> _visibleMeetingIds = <String>{};

  static void markVisible(String meetingId) =>
      _visibleMeetingIds.add(meetingId);

  static void markHidden(String meetingId) =>
      _visibleMeetingIds.remove(meetingId);

  static bool isVisible(String meetingId) =>
      _visibleMeetingIds.contains(meetingId);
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
    widget.controller.addListener(_onControllerChanged);
  }

  @override
  void didUpdateWidget(covariant _MinimizedCallWindow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.removeListener(_onControllerChanged);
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
        color: const Color(0xFF0B0E13),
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
          child: Text(
            widget.controller.statusText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 10,
              fontWeight: FontWeight.w500,
            ),
          ),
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
    required int fallbackIndex,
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
    return 'User $fallbackIndex';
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
}) {
  final ids = _identityCandidates(participant.identity);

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
      : _MinimizedCallWindowState._displayNameForParticipant(
          participant,
          fallbackIndex: fallbackIndex,
        );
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
    final bg = _avatarColor(name);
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
        color: const Color(0xFF171C24),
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

  static Color _avatarColor(String seed) {
    final colors = <Color>[
      const Color(0xFF5E60CE),
      const Color(0xFF3A86FF),
      const Color(0xFF2A9D8F),
      const Color(0xFFE76F51),
      const Color(0xFFB5179E),
      const Color(0xFF577590),
    ];
    final index = seed.hashCode.abs() % colors.length;
    return colors[index];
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
    final initials = name.trim().isEmpty ? '' : isometrikInitials(name);
    final url = imageUrl?.trim() ?? '';
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: Colors.white10, width: 1.2),
      ),
      child: CircleAvatar(
        radius: size / 2,
        backgroundColor: _MiniProfileTile._avatarColor(name),
        foregroundImage: url.isEmpty ? null : NetworkImage(url),
        // Keep initials on error instead of throwing.
        onForegroundImageError: url.isEmpty ? null : (_, _) {},
        child: initials.isEmpty
            ? Icon(
                Icons.person_rounded,
                size: size * 0.6,
                color: Colors.white70,
              )
            : Text(
                initials,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: size * 0.38,
                  fontWeight: FontWeight.w600,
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
        color: const Color(0xFF171C24),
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
                  backgroundColor: Color(0xFFE76F51),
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
  const _TopOverlayIconButton({required this.icon, required this.onTap});

  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.black.withValues(alpha: 0.38),
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(11),
          child: Icon(icon, color: Colors.white70, size: 19),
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
  });

  final IconData icon;
  final VoidCallback onTap;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Material(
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
  }
}

/// Animated pulsing ring around the avatar during calling/ringing states.
class _PulsingRing extends StatefulWidget {
  const _PulsingRing({required this.diameter});

  final double diameter;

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
                border: Border.all(color: Colors.white24, width: 2),
              ),
            ),
          ),
        );
      },
    );
  }
}
