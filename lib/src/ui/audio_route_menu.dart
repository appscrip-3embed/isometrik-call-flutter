part of 'isometrik_call_page.dart';

/// Icon for an audio output, as on the control bar and in the route menu.
IconData _audioRouteIcon(IsometrikAudioRouteType type) => switch (type) {
  IsometrikAudioRouteType.receiver =>
    defaultTargetPlatform == TargetPlatform.iOS
        ? Icons.phone_iphone_rounded
        : Icons.phone_android_rounded,
  IsometrikAudioRouteType.speaker => Icons.volume_up_rounded,
  IsometrikAudioRouteType.bluetooth => Icons.bluetooth_audio_rounded,
  IsometrikAudioRouteType.wired => Icons.headphones_rounded,
  IsometrikAudioRouteType.car => Icons.directions_car_rounded,
  IsometrikAudioRouteType.airplay => Icons.airplay_rounded,
  IsometrikAudioRouteType.unknown => Icons.speaker_rounded,
};

/// WhatsApp-style output picker shown above the audio button when AirPods /
/// a headset / car audio is connected. Returns the picked route, or null.
///
/// Video calls leave out the earpiece, as WhatsApp does.
Future<IsometrikAudioRoute?> _showAudioRouteMenu({
  required BuildContext context,
  required GlobalKey anchorKey,
  required List<IsometrikAudioRoute> routes,
  required bool isVideoCall,
}) {
  final visible = <IsometrikAudioRoute>[
    for (final r in routes)
      if (!isVideoCall ||
          r.type != IsometrikAudioRouteType.receiver ||
          r.isSelected)
        r,
  ];
  if (visible.isEmpty) return Future<IsometrikAudioRoute?>.value();

  final anchorBox = anchorKey.currentContext?.findRenderObject() as RenderBox?;
  final overlayBox =
      Navigator.of(context).overlay?.context.findRenderObject() as RenderBox?;
  Rect? anchor;
  if (anchorBox != null && overlayBox != null && anchorBox.hasSize) {
    final topLeft = anchorBox.localToGlobal(Offset.zero, ancestor: overlayBox);
    anchor = topLeft & anchorBox.size;
  }

  return showGeneralDialog<IsometrikAudioRoute>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Audio output',
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 160),
    pageBuilder: (BuildContext dialogContext, _, _) =>
        _AudioRouteMenu(anchor: anchor, routes: visible),
    transitionBuilder: (_, Animation<double> animation, _, Widget child) {
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
      );
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.92, end: 1).animate(curved),
          alignment: Alignment.bottomCenter,
          child: child,
        ),
      );
    },
  );
}

class _AudioRouteMenu extends StatelessWidget {
  const _AudioRouteMenu({required this.anchor, required this.routes});

  /// Audio button rect in overlay coordinates; null → centered above the bar.
  final Rect? anchor;
  final List<IsometrikAudioRoute> routes;

  static const double _width = 260;
  static const double _rowHeight = 52;

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final padding = MediaQuery.paddingOf(context);
    final a =
        anchor ??
        Rect.fromCenter(
          center: Offset(screen.width / 2, screen.height - padding.bottom - 60),
          width: _kControlButtonSize,
          height: _kControlButtonSize,
        );
    final left = (a.center.dx - _width / 2)
        .clamp(12.0, math.max(12.0, screen.width - _width - 12))
        .toDouble();
    // Sit just above the button, overlapping the bar like WhatsApp.
    final bottom = screen.height - a.top + 6;

    return Stack(
      children: <Widget>[
        Positioned(
          left: left,
          bottom: bottom,
          width: _width,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(22),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 30, sigmaY: 30),
              child: Material(
                color: const Color(0xD9343436),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      for (final route in routes) _row(context, route),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _row(BuildContext context, IsometrikAudioRoute route) {
    final name = route.name.trim().isNotEmpty
        ? route.name.trim()
        : switch (route.type) {
            IsometrikAudioRouteType.receiver => 'Phone',
            IsometrikAudioRouteType.speaker => 'Speaker',
            IsometrikAudioRouteType.bluetooth => 'Bluetooth',
            IsometrikAudioRouteType.wired => 'Headphones',
            IsometrikAudioRouteType.car => 'Car audio',
            IsometrikAudioRouteType.airplay => 'AirPlay',
            IsometrikAudioRouteType.unknown => 'Audio output',
          };
    return InkWell(
      onTap: () => Navigator.of(context).pop(route),
      child: SizedBox(
        height: _rowHeight,
        child: Row(
          children: <Widget>[
            SizedBox(
              width: 44,
              child: route.isSelected
                  ? const Icon(
                      Icons.check_rounded,
                      color: Colors.white,
                      size: 20,
                    )
                  : null,
            ),
            Icon(_audioRouteIcon(route.type), color: Colors.white, size: 24),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 17,
                  fontWeight: FontWeight.w400,
                ),
              ),
            ),
            const SizedBox(width: 16),
          ],
        ),
      ),
    );
  }
}
