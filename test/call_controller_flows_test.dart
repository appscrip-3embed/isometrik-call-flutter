import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call_platform_interface.dart';
import 'package:isometrik_flutter_call/src/api/isometrik_http_client.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _FakePlatform extends IsometrikFlutterCallPlatform
    with MockPlatformInterfaceMixin {
  final StreamController<Map<String, dynamic>> nativeEvents =
      StreamController<Map<String, dynamic>>.broadcast();

  @override
  Stream<Map<String, dynamic>> events() => nativeEvents.stream;

  @override
  Future<void> endCurrentCall({
    String? callId,
    String reason = 'local',
  }) async {}

  @override
  Future<void> cancelScheduledHangup() async {}
}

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
        requests.add('${req.method} ${req.url.path}');
        return reply(req);
      }),
    ),
  );

  int count(String path) => requests.where((r) => r.endsWith(path)).length;
}

Uint8List _mqtt(Map<String, dynamic> json) =>
    Uint8List.fromList(utf8.encode(jsonEncode(json)));

Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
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
    // permission_handler: everything granted.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('flutter.baseflow.com/permissions/methods'),
          (call) async {
            final asked = (call.arguments as List<Object?>?) ?? <Object?>[];
            return switch (call.method) {
              'requestPermissions' => <int, int>{
                for (final p in asked) p! as int: 1,
              },
              _ => 1,
            };
          },
        );
  });

  setUp(() {
    // No CallKit, AudioSwitch or foreground service in these tests.
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    server = _Server();
    sdk.debugMeetingRepository = server.repository();
    sdk.session.deviceId = 'dev-1';
    sdk.terminalActionRetryDelay = Duration.zero;
    sdk.meetingRouterContext
      ..currentUserId = 'me'
      ..callDetailsMeetingId = null
      ..uiMeetingId = null
      ..nativeCallActive = false
      ..outgoingCallPending = false;
  });

  tearDown(() => debugDefaultTargetPlatformOverride = null);

  IsometrikCallController call(String mid, {bool outgoing = true}) =>
      IsometrikCallController(
        sdk: sdk,
        meetingId: mid,
        peerName: 'Ana',
        isOutgoing: outgoing,
      );

  test('a video accept after this side gave up keeps the camera off', () async {
    final c = call('vid-1');
    sdk.mqtt.handlePayload(
      _mqtt(<String, dynamic>{
        'action': 'messagePublished',
        'meetingId': 'vid-1',
        'senderId': 'ana',
        'body': 'requestToSwitchToVideoCallAccepted',
      }),
    );
    await _settle();
    expect(c.hasVideo, isFalse);
    expect(c.isVideoUpgradePending, isFalse);
    c.dispose();
  });

  test('a failed accept rejects, so the caller stops ringing', () async {
    server.reply = (req) => req.url.path.endsWith('/accept')
        ? http.Response('{"error":"Gone","errorCode":3}', 410)
        : http.Response('{}', 200);
    final c = call('acc-1', outgoing: false);
    await c.handleIncomingAccepted();
    await _settle();
    expect(server.count('/meetings/v1/accept'), 1);
    expect(server.count('/meetings/v1/reject'), 1);
    expect(c.status, IsometrikCallStatus.ended);
    expect(c.endReason, IsometrikCallEndReason.failed);
    c.dispose();
  });

  test('a 1:1 call that grows: one invitee declining keeps it', () async {
    sdk.meetingRouterContext
      ..callDetailsMeetingId = 'grow-1'
      ..nativeCallActive = true;
    final c = call('grow-1');
    final added = await c.addMembers(<IsometrikEligibleMember>[
      IsometrikEligibleMember(userId: 'bob', userName: 'Bob'),
    ]);
    expect(added, isA<IsometrikSuccess<Null>>());
    expect(c.isMultiParty, isTrue);

    sdk.mqtt.handlePayload(
      _mqtt(<String, dynamic>{
        'action': 'joinRequestReject',
        'meetingId': 'grow-1',
        'userId': 'bob',
      }),
    );
    await _settle();
    expect(server.count('/meetings/v1/leave'), 0);
    expect(c.status, isNot(IsometrikCallStatus.ended));
    expect(sdk.meetingRouterContext.callDetailsMeetingId, 'grow-1');
    c.dispose();
  });
}
