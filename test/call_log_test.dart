import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';

void main() {
  final start = DateTime.utc(2026, 1, 1, 10);

  test('connected call: duration from connect to end', () {
    final e = IsometrikCallLogEntry(
      meetingId: 'm1',
      direction: IsometrikCallDirection.outgoing,
      endReason: IsometrikCallEndReason.completed,
      startedAt: start,
      connectedAt: start.add(const Duration(seconds: 5)),
      endedAt: start.add(const Duration(minutes: 2, seconds: 5)),
      isVideo: true,
      peerName: 'Ana',
    );
    expect(e.wasConnected, isTrue);
    expect(e.duration, const Duration(minutes: 2));
    expect(e.isMissed, isFalse);
    final json = e.toJson();
    expect(json['direction'], 'outgoing');
    expect(json['endReason'], 'completed');
    expect(json['durationSeconds'], 120);
    expect(json['isVideo'], isTrue);
    expect(json['peerName'], 'Ana');
    expect(e.toString(), contains('outgoing completed m1 120s'));
  });

  test('missed incoming call has no duration', () {
    final e = IsometrikCallLogEntry(
      meetingId: 'm2',
      direction: IsometrikCallDirection.incoming,
      endReason: IsometrikCallEndReason.missed,
      startedAt: start,
      endedAt: start.add(const Duration(seconds: 60)),
    );
    expect(e.wasConnected, isFalse);
    expect(e.duration, Duration.zero);
    expect(e.isMissed, isTrue);
    expect(e.toJson().containsKey('connectedAt'), isFalse);
    expect(e.toJson().containsKey('peerName'), isFalse);
  });

  test('a declined incoming call is not "missed"', () {
    final e = IsometrikCallLogEntry(
      meetingId: 'm3',
      direction: IsometrikCallDirection.incoming,
      endReason: IsometrikCallEndReason.declined,
      startedAt: start,
      endedAt: start,
    );
    expect(e.isMissed, isFalse);
  });

  test('call duration formatting', () {
    expect(IsometrikCallController.formatDuration(Duration.zero), '00:00');
    expect(
      IsometrikCallController.formatDuration(const Duration(seconds: 65)),
      '01:05',
    );
    expect(
      IsometrikCallController.formatDuration(
        const Duration(hours: 1, minutes: 2, seconds: 3),
      ),
      '01:02:03',
    );
  });
}
