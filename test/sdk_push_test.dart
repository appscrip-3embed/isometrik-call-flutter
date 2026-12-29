import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call_platform_interface.dart';
import 'package:isometrik_flutter_call/src/api/isometrik_http_client.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

/// Records native calls and lets the test push native events.
class _FakePlatform extends IsometrikFlutterCallPlatform
    with MockPlatformInterfaceMixin {
  final List<String> calls = <String>[];
  final Map<String, Map<String, dynamic>> reportedMetadata =
      <String, Map<String, dynamic>>{};
  final StreamController<Map<String, dynamic>> nativeEvents =
      StreamController<Map<String, dynamic>>.broadcast();

  @override
  Stream<Map<String, dynamic>> events() => nativeEvents.stream;

  @override
  Future<void> endCurrentCall({String? callId, String reason = 'local'}) async {
    calls.add('end(${callId ?? '-'}, $reason)');
  }

  @override
  Future<IsometrikReportIncomingCallResult> reportIncomingCall({
    required String callerName,
    required String callId,
    bool hasVideo = false,
    Map<String, dynamic>? metadata,
  }) async {
    calls.add('incoming($callId)');
    reportedMetadata[callId] = metadata ?? <String, dynamic>{};
    return const IsometrikReportIncomingCallResult();
  }

  @override
  Future<void> scheduleHangup({required double seconds}) async {
    calls.add('hangupIn($seconds)');
  }

  @override
  Future<void> cancelScheduledHangup() async {}

  @override
  Future<void> stopIncomingRinger() async {}

  void emit(String type, Map<String, dynamic> payload) =>
      nativeEvents.add(<String, dynamic>{'type': type, 'payload': payload});
}

/// Fake REST server: records `METHOD path`.
class _Server {
  final List<String> requests = <String>[];

  IsometrikMeetingRepository repository() => IsometrikMeetingRepository(
    IsometrikHttpClient(
      baseUrl: 'https://api.example.test',
      meetingHeaders: () => <String, String>{},
      authHeaders: () => <String, String>{},
      httpClient: MockClient((req) async {
        requests.add('${req.method} ${req.url.path}');
        return http.Response('{}', 200);
      }),
    ),
  );

  List<String> get rejects =>
      requests.where((r) => r.contains('/reject')).toList();
  List<String> get publishes =>
      requests.where((r) => r.contains('/publish/message')).toList();
}

Future<void> _settle() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Map<String, dynamic> _push(String id, {String createdBy = 'caller'}) =>
    <String, dynamic>{
      'meetingId': id,
      'createdBy': createdBy,
      'meetingDescription': 'Alice',
      'customType': 'AudioCall',
      // FCM data values are strings: nested JSON arrives encoded.
      'members': jsonEncode(<Map<String, dynamic>>[
        <String, dynamic>{'memberId': createdBy, 'memberName': 'Alice'},
        <String, dynamic>{'memberId': 'me', 'memberName': 'Me'},
      ]),
      'rtcToken': 'secret-token',
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final sdk = IsometrikCallSdk.instance;
  final platform = _FakePlatform();
  late _Server server;

  setUpAll(() {
    IsometrikFlutterCallPlatform.instance = platform;
  });

  setUp(() {
    server = _Server();
    sdk.debugMeetingRepository = server.repository();
    sdk.terminalActionRetryDelay = Duration.zero;
    sdk.session
      ..deviceId = 'dev-1'
      ..clearSession();
    platform.calls.clear();
    sdk.meetingRouterContext
      ..currentUserId = 'me'
      ..callDetailsMeetingId = null
      ..uiMeetingId = null
      ..nativeCallActive = false
      ..outgoingCallPending = false;
  });

  group('meetingFromPushData', () {
    test('decodes JSON strings and unwraps a nested payload', () {
      final m = IsometrikCallSdk.meetingFromPushData(<String, dynamic>{
        'type': 'call',
        'payload': jsonEncode(<String, dynamic>{
          'meetingId': 'M-1',
          'createdBy': 'u1',
          'members': <Map<String, dynamic>>[
            <String, dynamic>{'memberId': 'u1'},
            <String, dynamic>{'memberId': 'u2'},
            <String, dynamic>{'memberId': 'u3'},
          ],
        }),
      });
      expect(m?.meetingId, 'M-1');
      expect(m?.createdBy, 'u1');
      expect(m?.members, hasLength(3));
    });

    test('takes callId as the meeting id; nothing without one', () {
      expect(
        IsometrikCallSdk.meetingFromPushData(<String, dynamic>{
          'callId': 'C-1',
        })?.meetingId,
        'C-1',
      );
      expect(
        IsometrikCallSdk.meetingFromPushData(<String, dynamic>{
          'title': 'New message',
          'body': '{not json',
        }),
        isNull,
      );
    });
  });

  group('background isolate (no auto handling)', () {
    test('not a call: false, nothing rings', () async {
      expect(
        await sdk.handleIncomingCallPush(<String, dynamic>{'chat': 'hi'}),
        isFalse,
      );
      expect(platform.calls, isEmpty);
    });

    test('iOS: false (calls come through PushKit)', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        expect(await sdk.handleIncomingCallPush(_push('I-1')), isFalse);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
      expect(platform.calls, isEmpty);
    });

    test('rings natively with the no-answer time, never the RTC token, '
        'and returns while it rings; Decline rejects on the server', () async {
      sdk.session.updateSession(userId: 'me', userToken: 't');
      // Returns at once: firebase_messaging would hold the caller's cancel
      // push until this handler finished.
      expect(await sdk.handleIncomingCallPush(_push('B-1')), isTrue);
      expect(platform.calls, <String>['incoming(B-1)']);
      final meta = platform.reportedMetadata['B-1']!;
      expect(meta['ringSeconds'], 60);
      expect(meta.containsKey('rtcToken'), isFalse);
      expect(server.publishes, hasLength(1), reason: 'caller sees Ringing');

      platform.emit('callEnded', <String, dynamic>{
        'callId': 'B-1',
        'reason': 'local',
      });
      await _settle();
      expect(server.rejects, hasLength(1));
      expect(sdk.isMeetingTerminated('B-1'), isTrue);
    });

    test('rang out: rejected too, so the caller stops ringing', () async {
      sdk.session.updateSession(userId: 'me', userToken: 't');
      await sdk.handleIncomingCallPush(_push('B-2'));
      platform.emit('callEnded', <String, dynamic>{
        'callId': 'B-2',
        'reason': 'unanswered',
      });
      await _settle();
      expect(server.rejects, hasLength(1));
    });

    test('without a session: rings, sends nothing to the server', () async {
      await sdk.handleIncomingCallPush(_push('B-3'));
      expect(platform.calls, <String>['incoming(B-3)']);
      platform.emit('callEnded', <String, dynamic>{
        'callId': 'B-3',
        'reason': 'local',
      });
      await _settle();
      expect(server.requests, isEmpty);
    });

    test(
      'answered or taken over by the app: no reject, done listening',
      () async {
        sdk.session.updateSession(userId: 'me', userToken: 't');
        await sdk.handleIncomingCallPush(_push('B-4'));
        await sdk.handleIncomingCallPush(_push('B-5'));
        platform.emit('callAnswered', <String, dynamic>{'callId': 'B-4'});
        platform.emit('incomingCallClosed', <String, dynamic>{
          'callId': 'B-5',
          'outcome': 'declined',
        });
        await _settle();
        // The app's UI isolate owns these calls now: a later end is its job.
        for (final id in <String>['B-4', 'B-5']) {
          platform.emit('callEnded', <String, dynamic>{
            'callId': id,
            'reason': 'local',
          });
        }
        await _settle();
        expect(server.rejects, isEmpty);
      },
    );

    test('events of another call are ignored', () async {
      sdk.session.updateSession(userId: 'me', userToken: 't');
      await sdk.handleIncomingCallPush(_push('B-6'));
      platform.emit('callEnded', <String, dynamic>{
        'callId': 'OTHER',
        'reason': 'local',
      });
      await _settle();
      expect(server.rejects, isEmpty);
      platform.emit('callEnded', <String, dynamic>{
        'callId': 'B-6',
        'reason': 'local',
      });
      await _settle();
      expect(server.rejects, <String>['POST /meetings/v1/reject']);
    });

    test('the same push twice rings once', () async {
      await sdk.handleIncomingCallPush(_push('B-9'));
      await sdk.handleIncomingCallPush(_push('B-9'));
      expect(platform.calls, <String>['incoming(B-9)']);
      platform.emit('callAnswered', <String, dynamic>{'callId': 'B-9'});
      await _settle();
    });

    test('own call (another device of the caller): not rung', () async {
      expect(
        await sdk.handleIncomingCallPush(_push('B-7', createdBy: 'me')),
        isTrue,
      );
      expect(platform.calls, isEmpty);
    });

    test(
      'the caller hung up: stops ringing; a late call push is ignored',
      () async {
        expect(
          await sdk.handleIncomingCallPush(<String, dynamic>{
            'meetingId': 'B-8',
            'action': IsometrikMeetingAction.meetingEnded.rawValue,
          }),
          isTrue,
        );
        expect(platform.calls, <String>['end(B-8, remoteEnded)']);
        expect(sdk.isMeetingTerminated('B-8'), isTrue);

        expect(await sdk.handleIncomingCallPush(_push('B-8')), isTrue);
        expect(platform.calls, hasLength(1), reason: 'did not ring');
      },
    );
  });

  group('app running (auto handling)', () {
    setUpAll(() {
      sdk.enableAutoCallHandling(onShowCallPage: (_) {});
    });

    setUp(() {
      sdk.session.configuration = IsometrikCallConfiguration(
        accountId: 'acc',
        projectId: 'proj',
        keysetId: 'keyset',
        licenseKey: 'license',
        appSecret: 'app',
        userSecret: 'user',
        callHangupTimeOnNoAnswerSeconds: 45,
      );
    });

    test('a push rings through the usual incoming path', () async {
      expect(await sdk.handleIncomingCallPush(_push('A-1')), isTrue);
      expect(
        platform.calls,
        containsAllInOrder(<String>['incoming(A-1)', 'hangupIn(45.0)']),
      );
      platform.emit('callEnded', <String, dynamic>{
        'callId': 'A-1',
        'reason': 'local',
      });
      await _settle();
    });

    test('adopting a call the FCM isolate rang: no second report, '
        'and the no-answer timer is not restarted', () async {
      platform.emit('incomingVoipPush', <String, dynamic>{
        'payload': <String, dynamic>{
          'meetingId': 'A-2',
          'createdBy': 'caller',
          'customType': 'AudioCall',
        },
        'callId': 'A-2',
        'callerName': 'Alice',
        'hasVideo': false,
        'nativeCallKitReported': true,
      });
      await _settle();
      expect(platform.calls.where((c) => c.startsWith('incoming(')), isEmpty);
      expect(platform.calls.where((c) => c.startsWith('hangupIn(')), isEmpty);

      // The FCM isolate got the decline: the app drops the call too.
      final log = sdk.callLog.firstWhere((e) => e.meetingId == 'A-2');
      platform.emit('incomingCallClosed', <String, dynamic>{
        'callId': 'A-2',
        'outcome': 'declined',
      });
      final entry = await log.timeout(const Duration(seconds: 2));
      expect(entry.endReason, IsometrikCallEndReason.declined);
      expect(sdk.isMeetingTerminated('A-2'), isTrue);
    });

    test(
      'incomingCallClosed for a call that is not ringing: ignored',
      () async {
        platform.emit('incomingCallClosed', <String, dynamic>{
          'callId': 'NOPE',
          'outcome': 'unanswered',
        });
        await _settle();
        expect(sdk.isMeetingTerminated('NOPE'), isFalse);
      },
    );

    test(
      'the caller hung up (push while ringing): missed call logged',
      () async {
        await sdk.handleIncomingCallPush(_push('A-3'));
        final log = sdk.callLog.firstWhere((e) => e.meetingId == 'A-3');
        await sdk.handleIncomingCallPush(<String, dynamic>{
          'meetingId': 'A-3',
          'action': IsometrikMeetingAction.meetingEnded.rawValue,
        });
        final entry = await log.timeout(const Duration(seconds: 2));
        expect(entry.endReason, IsometrikCallEndReason.missed);
        expect(sdk.isMeetingTerminated('A-3'), isTrue);
      },
    );
  });
}
