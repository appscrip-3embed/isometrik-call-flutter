// Drives LiveKit room events by hand (LiveKit-internal API), for the
// connection-health tests.
// ignore_for_file: invalid_use_of_internal_member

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
import 'package:livekit_client/livekit_client.dart';
// A remote participant for room events; LiveKit builds them only from
// server info.
// ignore: implementation_imports
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk;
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

  group('someone else adds people to a live 1:1 call', () {
    Uint8List ringing(String mid, String from) => _mqtt(<String, dynamic>{
      'action': 'messagePublished',
      'meetingId': mid,
      'senderId': from,
      'body': 'callRinging',
    });

    test('the timer stays; the call becomes a group call', () async {
      sdk.meetingRouterContext
        ..callDetailsMeetingId = 'added-1'
        ..uiMeetingId = 'added-1';
      server.reply = (req) => http.Response('{}', 200);
      final c = call('added-1', outgoing: false)..debugMarkConnected();
      expect(c.isMultiParty, isFalse);

      sdk.mqtt.handlePayload(ringing('added-1', 'cara'));
      await _settle();
      expect(c.status, IsometrikCallStatus.connected);
      expect(c.statusText, isNot('Ringing…'));
      expect(c.isMultiParty, isTrue);

      // The member list is loaded so the new invitee shows up.
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(server.count('/meetings/v1/members'), greaterThan(0));

      // Cara declining no longer ends this call.
      sdk.mqtt.handlePayload(
        _mqtt(<String, dynamic>{
          'action': 'joinRequestReject',
          'meetingId': 'added-1',
          'userId': 'cara',
        }),
      );
      await _settle();
      expect(c.status, IsometrikCallStatus.connected);
      c.dispose();
    });

    test('an invitee declining unheard keeps the call', () async {
      sdk.meetingRouterContext
        ..callDetailsMeetingId = 'added-2'
        ..uiMeetingId = 'added-2';
      final c = call('added-2', outgoing: false)..debugMarkConnected();
      sdk.mqtt.handlePayload(
        _mqtt(<String, dynamic>{
          'action': 'joinRequestReject',
          'meetingId': 'added-2',
          'userId': 'cara',
        }),
      );
      await _settle();
      expect(c.status, IsometrikCallStatus.connected);
      expect(c.isMultiParty, isTrue);
      c.dispose();
    });

    test('an outgoing call still goes calling → ringing', () async {
      sdk.meetingRouterContext.uiMeetingId = 'ring-1';
      final c = call('ring-1');
      sdk.mqtt.handlePayload(ringing('ring-1', 'ana'));
      await _settle();
      expect(c.status, IsometrikCallStatus.ringing);
      expect(c.isMultiParty, isFalse);
      c.dispose();
    });
  });

  group('connection health', () {
    setUp(
      () => IsometrikCallController.peerLostTimeout = const Duration(
        milliseconds: 50,
      ),
    );
    tearDown(
      () =>
          IsometrikCallController.peerLostTimeout = const Duration(seconds: 30),
    );

    Future<RemoteParticipant> peer(Room room) async =>
        (await RemoteParticipant.createFromInfo(
          room: room,
          info: lk.ParticipantInfo(sid: 'PA_ana', identity: 'ana', name: 'Ana'),
        )).participant;

    test('network change: "Reconnecting…" until media is back', () async {
      final room = Room();
      final c = call('net-1')..debugAttachRoom(room);
      room.events.emit(
        ParticipantConnectedEvent(participant: await peer(room)),
      );
      await _settle();
      room.events.emit(const RoomReconnectingEvent());
      await _settle();
      expect(c.isReconnecting, isTrue);
      expect(c.statusText, 'Reconnecting…');
      room.events.emit(const RoomReconnectedEvent());
      await _settle();
      expect(c.isReconnecting, isFalse);
      expect(c.status, IsometrikCallStatus.connected);
      c.dispose();
    });

    test('media room lost: the call ends and leaves', () async {
      final room = Room();
      final c = call('lost-1')..debugAttachRoom(room);
      room.events.emit(
        ParticipantConnectedEvent(participant: await peer(room)),
      );
      // Our own leave: nothing to do.
      room.events.emit(
        RoomDisconnectedEvent(reason: DisconnectReason.clientInitiated),
      );
      await _settle();
      expect(c.status, IsometrikCallStatus.connected);

      room.events.emit(
        RoomDisconnectedEvent(reason: DisconnectReason.serverShutdown),
      );
      await _settle();
      expect(c.status, IsometrikCallStatus.ended);
      expect(c.endReason, IsometrikCallEndReason.completed);
      expect(server.count('/meetings/v1/leave'), 1);
      c.dispose();
    });

    test('1:1: the other phone drops and does not come back', () async {
      final room = Room();
      final c = call('drop-1')..debugAttachRoom(room);
      final ana = await peer(room);
      room.events.emit(ParticipantConnectedEvent(participant: ana));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(c.status, IsometrikCallStatus.connected, reason: 'peer joined');

      room.events.emit(ParticipantDisconnectedEvent(participant: ana));
      await _settle();
      expect(c.isReconnecting, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(c.status, IsometrikCallStatus.ended);
      expect(server.count('/meetings/v1/leave'), 1);
      c.dispose();
    });

    test('1:1: the other phone comes back in time', () async {
      final room = Room();
      final c = call('drop-2')..debugAttachRoom(room);
      final ana = await peer(room);
      room.events.emit(ParticipantDisconnectedEvent(participant: ana));
      await _settle();
      room.events.emit(ParticipantConnectedEvent(participant: ana));
      await _settle();
      expect(c.isReconnecting, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(c.status, IsometrikCallStatus.connected);
      c.dispose();
    });

    test('group call: someone leaving never ends it', () async {
      final room = Room();
      final c = IsometrikCallController(
        sdk: sdk,
        meetingId: 'grp-1',
        peerName: 'Team',
        isOutgoing: true,
        isGroupCall: true,
      )..debugAttachRoom(room);
      final ana = await peer(room);
      room.events.emit(ParticipantDisconnectedEvent(participant: ana));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(c.status, IsometrikCallStatus.connected);
      expect(c.isReconnecting, isFalse);
      c.dispose();
    });
  });
}
