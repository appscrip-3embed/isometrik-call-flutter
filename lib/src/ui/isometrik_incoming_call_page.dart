import 'dart:async';

import 'package:flutter/material.dart';

import '../models/models.dart';
import '../sdk/isometrik_call_sdk.dart';
import 'initials.dart';

/// Full-screen ringing UI with Accept / Decline, for when the SDK has no
/// system incoming screen ([IsometrikCallSdk.usesInAppIncomingUi], i.e. iOS
/// with `usePushKit: false`).
///
/// Show it from `enableAutoCallHandling(onShowIncomingCall: ...)`. It closes
/// itself when the call stops ringing (answered, declined, caller cancelled,
/// timed out). Accept hands over to `onShowCallPage`, like a CallKit answer.
///
/// Laid out like the CallKit screen: [appIcon] + "[appName] Audio/Video" on
/// top, then one title — the group name for a group call (never the caller),
/// the caller's name for 1:1.
class IsometrikIncomingCallPage extends StatefulWidget {
  const IsometrikIncomingCallPage({
    super.key,
    required this.sdk,
    required this.call,
    this.appName,
    this.appIcon,
  });

  final IsometrikCallSdk sdk;
  final IsometrikIncomingCall call;

  /// Host app name for the top line ("`<appName> Audio`"). Without it the line
  /// reads "Audio call" / "Video call".
  final String? appName;

  /// Small host app icon shown before the top line (drawn at 22×22, rounded).
  final Widget? appIcon;

  static Future<void> show(
    BuildContext context, {
    required IsometrikCallSdk sdk,
    required IsometrikIncomingCall call,
    String? appName,
    Widget? appIcon,
    bool useRootNavigator = true,
  }) {
    return Navigator.of(context, rootNavigator: useRootNavigator).push<void>(
      PageRouteBuilder<void>(
        opaque: true,
        transitionDuration: const Duration(milliseconds: 220),
        pageBuilder: (_, _, _) => IsometrikIncomingCallPage(
          sdk: sdk,
          call: call,
          appName: appName,
          appIcon: appIcon,
        ),
        transitionsBuilder: (_, animation, _, child) =>
            FadeTransition(opacity: animation, child: child),
      ),
    );
  }

  @override
  State<IsometrikIncomingCallPage> createState() =>
      _IsometrikIncomingCallPageState();
}

class _IsometrikIncomingCallPageState extends State<IsometrikIncomingCallPage> {
  bool _busy = false;
  bool _closed = false;

  @override
  void initState() {
    super.initState();
    // Ringtone + vibration are driven by the SDK (native ringer) and stop
    // when [IsometrikCallSdk.inAppIncomingCall] clears.
    widget.sdk.inAppIncomingCall.addListener(_onIncomingChanged);
    // Already over (e.g. caller cancelled before the route was pushed).
    WidgetsBinding.instance.addPostFrameCallback((_) => _onIncomingChanged());
  }

  @override
  void dispose() {
    widget.sdk.inAppIncomingCall.removeListener(_onIncomingChanged);
    super.dispose();
  }

  void _onIncomingChanged() {
    final current = widget.sdk.inAppIncomingCall.value;
    if (current?.meetingId != widget.call.meetingId) _close();
  }

  /// Removes this route wherever it is: on Accept the call page may already
  /// sit on top, so a plain `pop` could close the wrong screen.
  void _close() {
    if (_closed || !mounted) return;
    _closed = true;
    final route = ModalRoute.of(context);
    if (route == null) return;
    final navigator = Navigator.of(context);
    if (route.isCurrent) {
      navigator.pop();
    } else if (route.isActive) {
      navigator.removeRoute(route);
    }
  }

  Future<void> _answer() async {
    if (_busy) return;
    setState(() => _busy = true);
    await widget.sdk.answerInAppIncomingCall(widget.call.meetingId);
    _close();
  }

  Future<void> _decline() async {
    if (_busy) return;
    setState(() => _busy = true);
    await widget.sdk.declineInAppIncomingCall(widget.call.meetingId);
    _close();
  }

  @override
  Widget build(BuildContext context) {
    final call = widget.call;
    // Top line like CallKit: "<App> Audio" / "<App> Video". The title below
    // is the group name for a group call, the caller for 1:1.
    final appName = widget.appName?.trim() ?? '';
    final kind = call.hasVideo ? 'Video' : 'Audio';
    final topLine = appName.isEmpty ? '$kind call' : '$appName $kind';
    final appIcon = widget.appIcon;
    return PopScope(
      // Back = decline, like swiping away a ringing call.
      canPop: _closed,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_decline());
      },
      child: Scaffold(
        backgroundColor: const Color(0xFF0D1019),
        body: DecoratedBox(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: <Color>[Color(0xFF05070D), Color(0xFF141A23)],
            ),
          ),
          child: SafeArea(
            child: Column(
              children: <Widget>[
                const SizedBox(height: 56),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: <Widget>[
                      if (appIcon != null) ...<Widget>[
                        ClipRRect(
                          borderRadius: BorderRadius.circular(5),
                          child: SizedBox.square(dimension: 22, child: appIcon),
                        ),
                        const SizedBox(width: 8),
                      ],
                      Flexible(
                        child: Text(
                          topLine,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 18,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: Text(
                    call.callerName,
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 34,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const Spacer(flex: 2),
                _Avatar(name: call.callerName, imageUrl: call.callerImageUrl),
                const Spacer(flex: 3),
                Padding(
                  padding: const EdgeInsets.fromLTRB(48, 0, 48, 40),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: <Widget>[
                      _RoundAction(
                        icon: Icons.call_end_rounded,
                        label: 'Decline',
                        color: Colors.red,
                        onTap: _busy ? null : _decline,
                      ),
                      _RoundAction(
                        icon: call.hasVideo
                            ? Icons.videocam_rounded
                            : Icons.call_rounded,
                        label: 'Accept',
                        color: Colors.green,
                        onTap: _busy ? null : _answer,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Avatar extends StatelessWidget {
  const _Avatar({required this.name, this.imageUrl});

  final String name;
  final String? imageUrl;

  @override
  Widget build(BuildContext context) {
    final fallback = Center(
      child: Text(
        isometrikInitials(name),
        style: const TextStyle(
          color: Colors.white,
          fontSize: 44,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
    final url = imageUrl?.trim() ?? '';
    return Container(
      width: 120,
      height: 120,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: const Color(0xFF2A3140),
        border: Border.all(color: Colors.white24, width: 2),
      ),
      clipBehavior: Clip.antiAlias,
      child: url.isEmpty
          ? fallback
          : Image.network(
              url,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => fallback,
            ),
    );
  }
}

class _RoundAction extends StatelessWidget {
  const _RoundAction({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Material(
          color: onTap == null ? color.withValues(alpha: 0.4) : color,
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Icon(icon, color: Colors.white, size: 32),
            ),
          ),
        ),
        const SizedBox(height: 10),
        Text(label, style: const TextStyle(color: Colors.white, fontSize: 14)),
      ],
    );
  }
}
