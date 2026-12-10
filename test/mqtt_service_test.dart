import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';

Uint8List _bytes(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  test('valid payload is emitted as a meeting', () async {
    final mqtt = IsometrikMqttService();
    final events = <IsometrikMeeting>[];
    final sub = mqtt.meetingEvents.listen(events.add);
    mqtt.handlePayload(
      _bytes('{"action":"meetingCreated","meetingId":"m1","senderId":"u2"}'),
    );
    await Future<void>.delayed(Duration.zero);
    expect(events.single.meetingId, 'm1');
    expect(events.single.meetingAction, IsometrikMeetingAction.meetingCreated);
    await sub.cancel();
  });

  test('malformed and non-object payloads are dropped', () async {
    final mqtt = IsometrikMqttService();
    final events = <IsometrikMeeting>[];
    final sub = mqtt.meetingEvents.listen(events.add);
    mqtt.handlePayload(_bytes('not json'));
    mqtt.handlePayload(_bytes('[1,2,3]'));
    mqtt.handlePayload(Uint8List.fromList(<int>[0xff, 0xfe]));
    await Future<void>.delayed(Duration.zero);
    expect(events, isEmpty);
    await sub.cancel();
  });
}
