/// Kind of audio output a call can play through.
enum IsometrikAudioRouteType {
  /// Phone earpiece ("iPhone" / "Phone").
  receiver,
  speaker,
  bluetooth,
  wired,
  car,
  airplay,
  unknown;

  static IsometrikAudioRouteType parse(Object? raw) {
    final v = raw is String ? raw.trim().toLowerCase() : '';
    for (final t in values) {
      if (t.name == v) return t;
    }
    return unknown;
  }
}

/// An audio output the user can switch the call to (speaker, AirPods, …).
class IsometrikAudioRoute {
  const IsometrikAudioRoute({
    required this.id,
    required this.name,
    required this.type,
    this.isSelected = false,
  });

  factory IsometrikAudioRoute.fromMap(Map<Object?, Object?> map) {
    final type = IsometrikAudioRouteType.parse(map['type']);
    final id = (map['id'] as String?)?.trim() ?? '';
    final name = (map['name'] as String?)?.trim() ?? '';
    return IsometrikAudioRoute(
      id: id.isEmpty ? type.name : id,
      name: name,
      type: type,
      isSelected: map['selected'] == true,
    );
  }

  /// Parses the list sent by the native layer. Bad entries are skipped.
  static List<IsometrikAudioRoute> listFrom(Object? raw) {
    if (raw is! List) return const <IsometrikAudioRoute>[];
    return <IsometrikAudioRoute>[
      for (final e in raw)
        if (e is Map) IsometrikAudioRoute.fromMap(e),
    ];
  }

  final String id;
  final String name;
  final IsometrikAudioRouteType type;
  final bool isSelected;

  /// AirPods, headset, car… — anything that isn't the phone itself.
  bool get isExternal =>
      type != IsometrikAudioRouteType.receiver &&
      type != IsometrikAudioRouteType.speaker;

  @override
  bool operator ==(Object other) =>
      other is IsometrikAudioRoute &&
      other.id == id &&
      other.name == name &&
      other.type == type &&
      other.isSelected == isSelected;

  @override
  int get hashCode => Object.hash(id, name, type, isSelected);
}
