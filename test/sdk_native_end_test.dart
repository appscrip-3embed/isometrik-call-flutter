import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

/// Records native calls; everything else keeps the interface default.
class _FakePlatform extends IsometrikFlutterCallPlatform
    with MockPlatformInterfaceMixin {
  final List<String> calls = <String>[];

  @override
  Future<void> endCurrentCall({String? callId, String reason = 'local'}) async {
    calls.add('endCurrentCall(${callId ?? '-'}, $reason)');
  }

  @override
  Future<void> cancelScheduledHangup() async =>
      calls.add('cancelScheduledHangup');

  @override
  Future<void> startCallTone({required String tone, bool speaker = false}) =>
      throw UnimplementedError();

  @override
  Future<void> stopIncomingRinger() async {}
}

IsometrikCallLogEntry _entry(String mid, IsometrikCallEndReason reason) =>
    IsometrikCallLogEntry(
      meetingId: mid,
      direction: IsometrikCallDirection.incoming,
      endReason: reason,
      startedAt: DateTime(2026),
      endedAt: DateTime(2026),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _FakePlatform platform;
  final sdk = IsometrikCallSdk.instance;

  setUp(() {
    platform = _FakePlatform();
    IsometrikFlutterCallPlatform.instance = platform;
  });

  group('endNativeCall', () {
    test('ends the current call and resets call state', () async {
      sdk.meetingRouterContext.callDetailsMeetingId = 'cur-1';
      await sdk.endNativeCall(reason: IsometrikNativeEndReason.remoteEnded);
      expect(platform.calls, <String>[
        'cancelScheduledHangup',
        'endCurrentCall(-, remoteEnded)',
      ]);
      expect(sdk.meetingRouterContext.callDetailsMeetingId, isNull);
      // A server-side end is remembered so native echoes are ignored.
      expect(sdk.isMeetingTerminated('cur-1'), isTrue);
    });

    test('a local hang-up is not marked as terminated by the server', () async {
      sdk.meetingRouterContext.callDetailsMeetingId = 'cur-2';
      await sdk.endNativeCall();
      expect(platform.calls.last, 'endCurrentCall(-, local)');
      expect(sdk.isMeetingTerminated('cur-2'), isFalse);
    });

    test(
      'call waiting: ending the other call leaves the current one',
      () async {
        sdk.meetingRouterContext.callDetailsMeetingId = 'active-3';
        await sdk.endNativeCall(
          reason: IsometrikNativeEndReason.unanswered,
          meetingId: 'waiting-3',
        );
        expect(platform.calls, <String>[
          'endCurrentCall(waiting-3, unanswered)',
        ]);
        expect(sdk.meetingRouterContext.callDetailsMeetingId, 'active-3');
        expect(sdk.isMeetingTerminated('waiting-3'), isTrue);
        expect(sdk.isMeetingTerminated('active-3'), isFalse);
        sdk.meetingRouterContext.callDetailsMeetingId = null;
      },
    );
  });

  group('callLog', () {
    test('one entry per meeting: the first report wins', () async {
      final seen = <IsometrikCallLogEntry>[];
      final sub = sdk.callLog.listen(seen.add);
      sdk.reportCallLog(_entry('log-1', IsometrikCallEndReason.missed));
      sdk.reportCallLog(_entry('log-1', IsometrikCallEndReason.declined));
      sdk.reportCallLog(_entry('log-2', IsometrikCallEndReason.completed));
      sdk.reportCallLog(_entry('  ', IsometrikCallEndReason.completed));
      await Future<void>.delayed(Duration.zero);
      expect(seen.map((e) => '${e.meetingId}:${e.endReason.name}'), <String>[
        'log-1:missed',
        'log-2:completed',
      ]);
      await sub.cancel();
    });
  });

  test('isMeetingTerminated ignores empty ids', () {
    expect(sdk.isMeetingTerminated(null), isFalse);
    expect(sdk.isMeetingTerminated('  '), isFalse);
  });

  group('native facade', () {
    test(
      'tones are best-effort: a missing implementation never throws',
      () async {
        await sdk.native.startCallTone(IsometrikCallTone.ringback);
      },
    );
  });
}
