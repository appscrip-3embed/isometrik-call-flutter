/// Who placed the call, from this device's point of view.
enum IsometrikCallDirection { outgoing, incoming }

/// How a call finished. Drives call-history labels ("Missed", "Declined", …)
/// and the iOS CallKit end reason shown in Recents.
enum IsometrikCallEndReason {
  /// Connected, then someone hung up.
  completed,

  /// Outgoing: the caller hung up before anyone answered.
  cancelled,

  /// Outgoing: the callee declined. Incoming: you declined.
  declined,

  /// Outgoing: nobody answered before the no-answer timeout.
  noAnswer,

  /// Incoming: rang out or the caller cancelled before you answered.
  missed,

  /// Incoming: you answered on another of your devices.
  answeredElsewhere,

  /// The call could not be set up (network, permissions, API error).
  failed,
}

/// One finished call, emitted on `IsometrikCallSdk.callLog`.
///
/// The SDK does not persist entries — store them if your app shows a call
/// history.
class IsometrikCallLogEntry {
  const IsometrikCallLogEntry({
    required this.meetingId,
    required this.direction,
    required this.endReason,
    required this.startedAt,
    required this.endedAt,
    this.connectedAt,
    this.isVideo = false,
    this.isGroup = false,
    this.peerName,
    this.peerImageUrl,
  });

  final String meetingId;
  final IsometrikCallDirection direction;
  final IsometrikCallEndReason endReason;

  /// Outgoing: when the call was placed. Incoming: when it started ringing.
  final DateTime startedAt;

  /// When media connected; `null` if the call never connected.
  final DateTime? connectedAt;
  final DateTime endedAt;

  /// The call used video at any point.
  final bool isVideo;
  final bool isGroup;

  /// 1:1: the other person. Group: the group name.
  final String? peerName;
  final String? peerImageUrl;

  /// Talk time (zero when the call never connected).
  Duration get duration {
    final c = connectedAt;
    if (c == null || endedAt.isBefore(c)) return Duration.zero;
    return endedAt.difference(c);
  }

  bool get wasConnected => connectedAt != null;

  /// Incoming call the user never picked up (rang out or the caller hung up).
  bool get isMissed =>
      direction == IsometrikCallDirection.incoming &&
      endReason == IsometrikCallEndReason.missed;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'meetingId': meetingId,
    'direction': direction.name,
    'endReason': endReason.name,
    'startedAt': startedAt.toIso8601String(),
    if (connectedAt != null) 'connectedAt': connectedAt!.toIso8601String(),
    'endedAt': endedAt.toIso8601String(),
    'durationSeconds': duration.inSeconds,
    'isVideo': isVideo,
    'isGroup': isGroup,
    if (peerName != null) 'peerName': peerName,
    if (peerImageUrl != null) 'peerImageUrl': peerImageUrl,
  };

  @override
  String toString() =>
      'IsometrikCallLogEntry(${direction.name} ${endReason.name} '
      '$meetingId ${duration.inSeconds}s)';
}
