import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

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
    return const IsometrikReportIncomingCallResult();
  }

  @override
  Future<void> cancelScheduledHangup() async {}

  @override
  Future<void> stopIncomingRinger() async {}
}

/// Fake REST server: records `METHOD path?query` and answers with [reply].
class _Server {
  final List<String> requests = <String>[];
  http.Response Function(http.Request req) reply = (_) =>
      http.Response('{}', 200);

  IsometrikMeetingRepository repository() => IsometrikMeetingRepository(
    IsometrikHttpClient(
      baseUrl: 'https://api.example.test',
      meetingHeaders: () => <String, String>{},
      authHeaders: () => <String, String>{},
      httpClient: MockClient((req) async {
        final q = req.url.query;
        requests.add('${req.method} ${req.url.path}${q.isEmpty ? '' : '?$q'}');
        return reply(req);
      }),
    ),
  );

  List<String> get leaves =>
      requests.where((r) => r.contains('/leave')).toList();
  List<String> get rejects =>
      requests.where((r) => r.contains('/reject')).toList();
}

Uint8List _mqtt(Map<String, dynamic> json) =>
    Uint8List.fromList(utf8.encode(jsonEncode(json)));

Future<void> _settle() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final sdk = IsometrikCallSdk.instance;
  final platform = _FakePlatform();
  late _Server server;

  setUpAll(() {
    IsometrikFlutterCallPlatform.instance = platform;
    sdk.attachMeetingRouterToMqtt();
    sdk.enableAutoCallHandling(onShowCallPage: (_) {});
  });

  setUp(() {
    server = _Server();
    sdk.debugMeetingRepository = server.repository();
    sdk.session.deviceId = 'dev-1';
    sdk.terminalActionRetryDelay = Duration.zero;
    platform.calls.clear();
    sdk.meetingRouterContext
      ..currentUserId = 'me'
      ..callDetailsMeetingId = null
      ..uiMeetingId = null
      ..nativeCallActive = false
      ..outgoingCallPending = false
      ..callAnsweredByDeviceId = null;
  });

  group('leave / reject once', () {
    test('a network failure is retried once', () async {
      var n = 0;
      server.reply = (_) {
        if (n++ == 0) throw http.ClientException('offline');
        return http.Response('{}', 200);
      };
      await sdk.leaveMeetingOnce('L-1');
      expect(server.leaves, hasLength(2));
      expect(sdk.isMeetingTerminated('L-1'), isTrue);
      // Done: a second end sends nothing.
      await sdk.leaveMeetingOnce('L-1');
      expect(server.leaves, hasLength(2));
    });

    test('still unreachable: a later end tries again', () async {
      server.reply = (_) => http.Response('', 503);
      await sdk.rejectCallOnce('R-1');
      expect(server.rejects, hasLength(2));
      expect(sdk.isMeetingTerminated('R-1'), isFalse);
      server.reply = (_) => http.Response('{}', 200);
      await sdk.rejectCallOnce('R-1');
      expect(server.rejects, hasLength(3));
      expect(sdk.isMeetingTerminated('R-1'), isTrue);
    });

    test('a client error is final: no retry', () async {
      server.reply = (_) =>
          http.Response('{"error":"Meeting not found","errorCode":1}', 404);
      await sdk.leaveMeetingOnce('L-2');
      expect(server.leaves, hasLength(1));
      expect(sdk.isMeetingTerminated('L-2'), isTrue);
    });
  });

  group('auto handler', () {
    test('decline payload without userId is the callee declining, '
        'not this user', () async {
      sdk.meetingRouterContext
        ..callDetailsMeetingId = 'D-1'
        ..nativeCallActive = true
        ..outgoingCallPending = true;
      // Only the caller (this user) is named in the payload.
      sdk.mqtt.handlePayload(
        _mqtt(<String, dynamic>{
          'action': 'joinRequestReject',
          'meetingId': 'D-1',
          'createdBy': 'me',
        }),
      );
      await _settle();
      // Callee declined: leave so the meeting closes server-side.
      expect(server.leaves, <String>[
        'DELETE /meetings/v1/leave?meetingId=D-1',
      ]);
      expect(platform.calls, contains('end(-, remoteEnded)'));
    });

    test('a group invitee declining keeps the call', () async {
      sdk.registerGroupCall('G-1');
      sdk.meetingRouterContext
        ..callDetailsMeetingId = 'G-1'
        ..nativeCallActive = true;
      sdk.mqtt.handlePayload(
        _mqtt(<String, dynamic>{
          'action': 'joinRequestReject',
          'meetingId': 'G-1',
          'userId': 'invitee',
        }),
      );
      await _settle();
      expect(server.leaves, isEmpty);
      expect(platform.calls, isEmpty);
      expect(sdk.meetingRouterContext.callDetailsMeetingId, 'G-1');
    });

    test(
      'call waiting: the held call ending does not end the ringing one',
      () async {
        sdk.meetingRouterContext
          ..callDetailsMeetingId = 'A-1'
          ..uiMeetingId = 'A-1'
          ..nativeCallActive = true
          ..callAnsweredByDeviceId = 'dev-1';
        await sdk.reportIncomingCallFromMeeting(
          IsometrikMeeting.fromJson(<String, dynamic>{
            'meetingId': 'B-1',
            'createdBy': 'caller-b',
          }),
        );
        expect(platform.calls, contains('incoming(B-1)'));
        expect(sdk.meetingRouterContext.callDetailsMeetingId, 'B-1');

        // The server ends A (the other side hung up) while B rings.
        sdk.mqtt.handlePayload(
          _mqtt(<String, dynamic>{
            'action': 'meetingEndedDueToNoUserPublishing',
            'meetingId': 'A-1',
          }),
        );
        await _settle();
        expect(platform.calls, contains('end(A-1, remoteEnded)'));
        expect(sdk.meetingRouterContext.callDetailsMeetingId, 'B-1');

        // Declining B now must not "return" to A, which is over.
        platform.nativeEvents.add(<String, dynamic>{
          'type': 'callEnded',
          'payload': <String, dynamic>{'callId': 'B-1'},
        });
        await _settle();
        expect(server.rejects, <String>['POST /meetings/v1/reject']);
        expect(sdk.meetingRouterContext.callDetailsMeetingId, isNull);
        expect(sdk.meetingRouterContext.nativeCallActive, isFalse);
      },
    );

    test('a failed accept rejects, so the caller stops ringing', () async {
      server.reply = (req) => req.url.path.endsWith('/accept')
          ? http.Response('{"error":"Gone","errorCode":3}', 410)
          : http.Response('{}', 200);
      sdk.meetingRouterContext
        ..callDetailsMeetingId = 'F-1'
        ..nativeCallActive = true;
      platform.nativeEvents.add(<String, dynamic>{
        'type': 'callAnswered',
        'payload': <String, dynamic>{'callId': 'F-1'},
      });
      await _settle();
      expect(server.requests, contains('POST /meetings/v1/accept'));
      expect(server.rejects, <String>['POST /meetings/v1/reject']);
      expect(platform.calls, contains('end(-, failed)'));
      expect(sdk.isMeetingTerminated('F-1'), isTrue);
    });
  });
}
