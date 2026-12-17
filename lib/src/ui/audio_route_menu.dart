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

  return _showCallPopup<IsometrikAudioRoute>(
    context: context,
    anchorKey: anchorKey,
    barrierLabel: strings.audioOutput,
    theme: theme,
    strings: strings,
    builder: (Rect? anchor) => _AudioRouteMenu(anchor: anchor, routes: visible),
  );
}

class _AudioRouteMenu extends StatelessWidget {
  const _AudioRouteMenu({required this.anchor, required this.routes});

  /// Audio button rect in overlay coordinates; null → centered above the bar.
  final Rect? anchor;
  final List<IsometrikAudioRoute> routes;

  @override
  Widget build(BuildContext context) {
    return _CallPopupPanel(
      anchor: anchor,
      children: <Widget>[for (final route in routes) _row(context, route)],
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
        height: _CallPopupPanel.rowHeight,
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
