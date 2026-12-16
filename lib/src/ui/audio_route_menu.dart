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
  required IsometrikCallTheme theme,
  required IsometrikCallStrings strings,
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
    barrierLabel: strings.audioOutput,
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 160),
    pageBuilder: (BuildContext dialogContext, _, _) =>
        IsometrikCallThemeScope.wrap(
          theme: theme,
          strings: strings,
          child: _AudioRouteMenu(anchor: anchor, routes: visible),
        ),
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
          width: IsometrikCallThemeScope.of(context).controlButtonSize,
          height: IsometrikCallThemeScope.of(context).controlButtonSize,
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
                color: IsometrikCallThemeScope.of(
                  context,
                ).surfaceColor.withValues(alpha: 0.88),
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
    final theme = IsometrikCallThemeScope.of(context);
    final s = IsometrikCallThemeScope.stringsOf(context);
    final name = route.name.trim().isNotEmpty
        ? route.name.trim()
        : switch (route.type) {
            IsometrikAudioRouteType.receiver => s.audioRoutePhone,
            IsometrikAudioRouteType.speaker => s.audioRouteSpeaker,
            IsometrikAudioRouteType.bluetooth => s.audioRouteBluetooth,
            IsometrikAudioRouteType.wired => s.audioRouteHeadphones,
            IsometrikAudioRouteType.car => s.audioRouteCar,
            IsometrikAudioRouteType.airplay => s.audioRouteAirPlay,
            IsometrikAudioRouteType.unknown => s.audioOutput,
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
                  ? Icon(
                      Icons.check_rounded,
                      color: theme.accentColor,
                      size: 20,
                    )
                  : null,
            ),
            Icon(
              _audioRouteIcon(route.type),
              color: theme.onSurfaceColor,
              size: 24,
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.resolvedBodyStyle.copyWith(fontSize: 17),
              ),
            ),
            const SizedBox(width: 16),
          ],
        ),
      ),
    );
  }
}
