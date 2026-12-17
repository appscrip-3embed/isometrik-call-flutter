import 'package:flutter/material.dart';

/// Colors, type and shapes of the SDK call screens ([IsometrikCallPage],
/// [IsometrikIncomingCallPage], the participants / add-people sheets and the
/// minimized window).
///
/// The default is a dark call UI that works on top of video. Override single
/// values with [copyWith], or derive one from the app's colors:
///
/// ```dart
/// IsometrikCallPageConfig(
///   theme: IsometrikCallTheme.fromColorScheme(
///     Theme.of(context).colorScheme,
///     fontFamily: 'Inter',
///   ),
/// )
/// ```
@immutable
class IsometrikCallTheme {
  const IsometrikCallTheme({
    this.backgroundGradient = const <Color>[
      Color(0xFF05070D),
      Color(0xFF0D1019),
      Color(0xFF141A23),
    ],
    this.surfaceColor = const Color(0xFF1C2129),
    this.tileColor = const Color(0xFF1F2328),
    this.sheetColor = const Color(0xFF121414),
    this.sheetRowColor = const Color(0xFF1F2222),
    this.onSurfaceColor = Colors.white,
    this.secondaryTextColor = const Color(0xB3FFFFFF),
    this.mutedTextColor = const Color(0xFF8D9598),
    this.accentColor = const Color(0xFF21C063),
    this.onAccentColor = Colors.black,
    this.dangerColor = const Color(0xFFE9184A),
    this.speakingColor = const Color(0xFF21C063),
    this.controlBarColor = const Color(0x8C3A3A3C),
    this.controlColor = const Color(0x33FFFFFF),
    this.controlIconColor = Colors.white,
    this.controlActiveColor = const Color(0xFFF4F1EA),
    this.controlActiveIconColor = const Color(0xFF111B21),
    this.scrimColor = const Color(0x8C000000),
    this.avatarPalette = const <Color>[
      Color(0xFF5E60CE),
      Color(0xFF3A86FF),
      Color(0xFF2A9D8F),
      Color(0xFFE76F51),
      Color(0xFFB5179E),
      Color(0xFF577590),
    ],
    this.fontFamily,
    this.titleStyle,
    this.statusStyle,
    this.tileNameStyle,
    this.bodyStyle,
    this.tileRadius = 14,
    this.cardRadius = 18,
    this.tileSpacing = 6,
    this.controlButtonSize = 56,
    this.maxTextScale = 1.3,
  });

  /// Dark call UI that picks up the app's accent ([ColorScheme.primary]) and
  /// error color. Video calls look best on dark backgrounds, so surfaces
  /// stay dark whatever the app's brightness.
  factory IsometrikCallTheme.fromColorScheme(
    ColorScheme scheme, {
    String? fontFamily,
  }) {
    return IsometrikCallTheme(
      accentColor: scheme.primary,
      onAccentColor: scheme.onPrimary,
      speakingColor: scheme.primary,
      dangerColor: scheme.error,
      fontFamily: fontFamily,
    );
  }

  /// Full-screen background of audio calls and empty video areas, top to
  /// bottom.
  final List<Color> backgroundGradient;

  /// Cards and banners laid over the call (video request prompt, toasts).
  final Color surfaceColor;

  /// Participant tile while the camera is off.
  final Color tileColor;

  /// Bottom sheets (participants, add people) and their rows.
  final Color sheetColor;
  final Color sheetRowColor;

  final Color onSurfaceColor;
  final Color secondaryTextColor;
  final Color mutedTextColor;

  /// Primary action color (accept, "Switch to video", selection ticks).
  final Color accentColor;
  final Color onAccentColor;

  /// End call, decline, stop sharing.
  final Color dangerColor;

  /// Border around the tile of whoever is talking.
  final Color speakingColor;

  /// Control bar pill and its round buttons.
  final Color controlBarColor;
  final Color controlColor;
  final Color controlIconColor;
  final Color controlActiveColor;
  final Color controlActiveIconColor;

  /// Behind name pills and floating buttons on video.
  final Color scrimColor;

  /// Initials avatar backgrounds, picked by name.
  final List<Color> avatarPalette;

  /// Applied to every text on the call screens.
  final String? fontFamily;

  /// Call title (name / group name).
  final TextStyle? titleStyle;

  /// "Calling…", timer, "Call ended".
  final TextStyle? statusStyle;

  /// Name pill on participant tiles.
  final TextStyle? tileNameStyle;

  /// Banners, toasts, sheet rows.
  final TextStyle? bodyStyle;

  final double tileRadius;
  final double cardRadius;

  /// Gap between participant tiles.
  final double tileSpacing;
  final double controlButtonSize;

  /// Largest system text scale applied to the call screens, so big
  /// accessibility font sizes never break the layout.
  final double maxTextScale;

  TextStyle get resolvedTitleStyle => _withFont(
    TextStyle(
      color: onSurfaceColor,
      fontSize: 20,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.1,
    ).merge(titleStyle),
  );

  TextStyle get resolvedStatusStyle => _withFont(
    TextStyle(
      color: secondaryTextColor,
      fontSize: 15,
      fontWeight: FontWeight.w400,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    ).merge(statusStyle),
  );

  TextStyle get resolvedTileNameStyle => _withFont(
    TextStyle(
      color: onSurfaceColor,
      fontSize: 13,
      fontWeight: FontWeight.w500,
    ).merge(tileNameStyle),
  );

  TextStyle get resolvedBodyStyle => _withFont(
    TextStyle(color: onSurfaceColor, fontSize: 14).merge(bodyStyle),
  );

  TextStyle _withFont(TextStyle style) =>
      fontFamily == null ? style : style.copyWith(fontFamily: fontFamily);

  /// Initials background for [seed] (stable per name).
  Color avatarColorFor(String seed) {
    if (avatarPalette.isEmpty) return surfaceColor;
    var hash = 0;
    for (final unit in seed.trim().toLowerCase().codeUnits) {
      hash = (hash * 31 + unit) & 0x7fffffff;
    }
    return avatarPalette[hash % avatarPalette.length];
  }

  IsometrikCallTheme copyWith({
    List<Color>? backgroundGradient,
    Color? surfaceColor,
    Color? tileColor,
    Color? sheetColor,
    Color? sheetRowColor,
    Color? onSurfaceColor,
    Color? secondaryTextColor,
    Color? mutedTextColor,
    Color? accentColor,
    Color? onAccentColor,
    Color? dangerColor,
    Color? speakingColor,
    Color? controlBarColor,
    Color? controlColor,
    Color? controlIconColor,
    Color? controlActiveColor,
    Color? controlActiveIconColor,
    Color? scrimColor,
    List<Color>? avatarPalette,
    String? fontFamily,
    TextStyle? titleStyle,
    TextStyle? statusStyle,
    TextStyle? tileNameStyle,
    TextStyle? bodyStyle,
    double? tileRadius,
    double? cardRadius,
    double? tileSpacing,
    double? controlButtonSize,
    double? maxTextScale,
  }) {
    return IsometrikCallTheme(
      backgroundGradient: backgroundGradient ?? this.backgroundGradient,
      surfaceColor: surfaceColor ?? this.surfaceColor,
      tileColor: tileColor ?? this.tileColor,
      sheetColor: sheetColor ?? this.sheetColor,
      sheetRowColor: sheetRowColor ?? this.sheetRowColor,
      onSurfaceColor: onSurfaceColor ?? this.onSurfaceColor,
      secondaryTextColor: secondaryTextColor ?? this.secondaryTextColor,
      mutedTextColor: mutedTextColor ?? this.mutedTextColor,
      accentColor: accentColor ?? this.accentColor,
      onAccentColor: onAccentColor ?? this.onAccentColor,
      dangerColor: dangerColor ?? this.dangerColor,
      speakingColor: speakingColor ?? this.speakingColor,
      controlBarColor: controlBarColor ?? this.controlBarColor,
      controlColor: controlColor ?? this.controlColor,
      controlIconColor: controlIconColor ?? this.controlIconColor,
      controlActiveColor: controlActiveColor ?? this.controlActiveColor,
      controlActiveIconColor:
          controlActiveIconColor ?? this.controlActiveIconColor,
      scrimColor: scrimColor ?? this.scrimColor,
      avatarPalette: avatarPalette ?? this.avatarPalette,
      fontFamily: fontFamily ?? this.fontFamily,
      titleStyle: titleStyle ?? this.titleStyle,
      statusStyle: statusStyle ?? this.statusStyle,
      tileNameStyle: tileNameStyle ?? this.tileNameStyle,
      bodyStyle: bodyStyle ?? this.bodyStyle,
      tileRadius: tileRadius ?? this.tileRadius,
      cardRadius: cardRadius ?? this.cardRadius,
      tileSpacing: tileSpacing ?? this.tileSpacing,
      controlButtonSize: controlButtonSize ?? this.controlButtonSize,
      maxTextScale: maxTextScale ?? this.maxTextScale,
    );
  }
}

/// Every user-facing text of the SDK call screens. Override to localize or to
/// match your app's wording.
@immutable
class IsometrikCallStrings {
  const IsometrikCallStrings({
    this.calling = 'Calling…',
    this.ringing = 'Ringing…',
    this.connecting = 'Connecting…',
    this.reconnecting = 'Reconnecting…',
    this.callEnded = 'Call ended',
    this.you = 'You',
    this.youAreMuted = 'You are muted',
    this.groupCall = 'Group call',
    this.voiceCall = 'Voice call',
    this.videoCall = 'Video call',
    this.accept = 'Accept',
    this.decline = 'Decline',
    this.videoUpgradeRequest = _defaultVideoUpgradeRequest,
    this.videoUpgradeAccept = 'Switch',
    this.videoUpgradeDecline = 'Not now',
    this.videoUpgradePending = 'Asking to switch to video…',
    this.cancel = 'Cancel',
    this.videoRequestDeclined = 'Video request declined',
    this.videoRequestTimedOut = 'No answer to your video request',
    this.participantJoined = _defaultJoined,
    this.participantLeft = _defaultLeft,
    this.inviteeDeclined = _defaultDeclined,
    this.presenting = _defaultPresenting,
    this.youAreSharing = "You're sharing your screen",
    this.stop = 'Stop',
    this.screenShareStartFailed = 'Could not start screen sharing.',
    this.resetZoom = 'Reset zoom',
    this.showParticipants = 'Show participants',
    this.hideParticipants = 'Hide participants',
    this.permissionsMissing =
        'Microphone or camera access is needed for this call.',
    this.retry = 'Retry',
    this.openSettings = 'Open Settings',
    this.participantFallbackName = _defaultParticipant,
    this.minimize = 'Minimize call',
    this.participants = 'Participants',
    this.addPeople = 'Add people',
    this.shareScreen = 'Share screen',
    this.audioOutput = 'Audio output',
    this.camera = 'Camera',
    this.flipCamera = 'Switch camera',
    this.mute = 'Mute',
    this.unmute = 'Unmute',
    this.endCall = 'End call',
    this.connectedCount = _defaultConnectedCount,
    this.connectedSection = 'Connected',
    this.notConnectedSection = 'Not connected',
    this.leftCall = 'Left',
    this.unknownParticipant = 'Unknown',
    this.add = 'Add',
    this.selectedCount = _defaultSelectedCount,
    this.searchPeopleHint = 'Search name or number',
    this.noOneToAdd = 'No one else to add',
    this.noSearchResults = _defaultNoResults,
    this.loadPeopleFailed = "Couldn't load people.",
    this.addPeopleFailed = "Couldn't add people. Try again.",
    this.audioRoutePhone = 'Phone',
    this.audioRouteSpeaker = 'Speaker',
    this.audioRouteBluetooth = 'Bluetooth',
    this.audioRouteHeadphones = 'Headphones',
    this.audioRouteCar = 'Car audio',
    this.audioRouteAirPlay = 'AirPlay',
    this.moreOptions = 'More options',
    this.holdCall = 'Hold call',
    this.resumeCall = 'Resume call',
    this.stopSharing = 'Stop sharing',
    this.callOnHold = 'Call on hold',
    this.resume = 'Resume',
    this.onHold = 'On hold',
    this.peerPutYouOnHold = _defaultPeerPutYouOnHold,
  });

  final String calling;
  final String ringing;
  final String connecting;

  /// Connected, but the media connection (yours or the other person's) is
  /// being restored.
  final String reconnecting;
  final String callEnded;

  /// Label of your own tile.
  final String you;
  final String youAreMuted;
  final String groupCall;
  final String voiceCall;
  final String videoCall;
  final String accept;
  final String decline;

  /// "Asha wants to switch to video".
  final String Function(String name) videoUpgradeRequest;
  final String videoUpgradeAccept;
  final String videoUpgradeDecline;
  final String videoUpgradePending;
  final String cancel;
  final String videoRequestDeclined;
  final String videoRequestTimedOut;
  final String Function(String name) participantJoined;
  final String Function(String name) participantLeft;
  final String Function(String name) inviteeDeclined;

  /// "Asha is presenting".
  final String Function(String name) presenting;
  final String youAreSharing;
  final String stop;
  final String screenShareStartFailed;

  /// Tooltip on the zoom chip shown while a shared screen is zoomed in.
  final String resetZoom;

  /// Handle that shows / hides the participant strip under a shared screen.
  final String showParticipants;
  final String hideParticipants;

  /// Shown when the controller has no more specific message.
  final String permissionsMissing;
  final String retry;
  final String openSettings;

  /// Name for a participant the app could not resolve ("User 2").
  final String Function(int index) participantFallbackName;

  // Accessibility labels.
  final String minimize;
  final String participants;
  final String addPeople;
  final String shareScreen;
  final String audioOutput;
  final String camera;
  final String flipCamera;
  final String mute;
  final String unmute;
  final String endCall;

  // Participants / add-people sheets.
  final String Function(int count) connectedCount;
  final String connectedSection;
  final String notConnectedSection;
  final String leftCall;
  final String unknownParticipant;
  final String add;
  final String Function(int count) selectedCount;
  final String searchPeopleHint;
  final String noOneToAdd;
  final String Function(String query) noSearchResults;
  final String loadPeopleFailed;
  final String addPeopleFailed;

  // Audio output picker.
  final String audioRoutePhone;
  final String audioRouteSpeaker;
  final String audioRouteBluetooth;
  final String audioRouteHeadphones;
  final String audioRouteCar;
  final String audioRouteAirPlay;

  // More (⋯) menu and hold.
  final String moreOptions;
  final String holdCall;
  final String resumeCall;
  final String stopSharing;

  /// Banner while this user has the call on hold.
  final String callOnHold;

  /// Button on that banner.
  final String resume;

  /// Label on the tile of a participant who put the call on hold.
  final String onHold;

  /// "Asha put you on hold" (1:1).
  final String Function(String name) peerPutYouOnHold;

  static String _defaultVideoUpgradeRequest(String name) =>
      '$name wants to switch to video';
  static String _defaultJoined(String name) => '$name joined';
  static String _defaultLeft(String name) => '$name left';
  static String _defaultDeclined(String name) => '$name declined';
  static String _defaultPresenting(String name) => '$name is presenting';
  static String _defaultParticipant(int index) => 'User $index';
  static String _defaultConnectedCount(int n) => '$n connected';
  static String _defaultSelectedCount(int n) => '$n selected';
  static String _defaultNoResults(String q) => 'No results for "$q"';
  static String _defaultPeerPutYouOnHold(String name) =>
      '$name put you on hold';
}

/// Makes an [IsometrikCallTheme] and [IsometrikCallStrings] available to the
/// call screens below it — including widgets returned by
/// `IsometrikCallPageConfig` builders, which read them with [of] /
/// [stringsOf].
class IsometrikCallThemeScope extends InheritedWidget {
  const IsometrikCallThemeScope({
    super.key,
    required this.theme,
    required this.strings,
    required super.child,
  });

  final IsometrikCallTheme theme;
  final IsometrikCallStrings strings;

  static IsometrikCallThemeScope? _scope(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<IsometrikCallThemeScope>();

  /// The nearest theme, or the default dark theme.
  static IsometrikCallTheme of(BuildContext context) =>
      _scope(context)?.theme ?? const IsometrikCallTheme();

  /// The nearest strings, or the English defaults.
  static IsometrikCallStrings stringsOf(BuildContext context) =>
      _scope(context)?.strings ?? const IsometrikCallStrings();

  /// Wraps [child] with the scope plus the theme's font, a light status bar
  /// and a capped text scale.
  static Widget wrap({
    required IsometrikCallTheme theme,
    required IsometrikCallStrings strings,
    required Widget child,
  }) {
    return IsometrikCallThemeScope(
      theme: theme,
      strings: strings,
      child: Builder(
        builder: (BuildContext context) {
          final media = MediaQuery.of(context);
          return MediaQuery(
            data: media.copyWith(
              textScaler: media.textScaler.clamp(
                maxScaleFactor: theme.maxTextScale,
              ),
            ),
            child: DefaultTextStyle.merge(
              style: theme.resolvedBodyStyle,
              child: child,
            ),
          );
        },
      ),
    );
  }

  @override
  bool updateShouldNotify(IsometrikCallThemeScope oldWidget) =>
      theme != oldWidget.theme || strings != oldWidget.strings;
}
