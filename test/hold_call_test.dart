// Hold call: controller state, the hold signal between participants, and the
// More (⋯) menu on the call page. Drives LiveKit room events by hand
// (LiveKit-internal API).
// ignore_for_file: invalid_use_of_internal_member

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call_platform_interface.dart';
import 'package:isometrik_flutter_call/src/api/isometrik_http_client.dart';
import 'package:livekit_client/livekit_client.dart';
// RemoteParticipant.createFromInfo needs the protobuf participant info.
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

  @override
  Future<List<Map<Object?, Object?>>> getAudioRoutes() async =>
      <Map<Object?, Object?>>[];

  @override
  Future<void> startCallTone({
    required String tone,
    bool speaker = false,
  }) async {}

  @override
  Future<void> stopCallTone({bool restoreAudioMode = false}) async {}
}

Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<RemoteParticipant> _peer(Room room, String identity) async =>
    (await RemoteParticipant.createFromInfo(
      room: room,
      info: lk.ParticipantInfo(
        sid: 'PA_$identity',
        identity: identity,
        name: identity,
      ),
    )).participant;

DataReceivedEvent _holdEvent(
  RemoteParticipant from, {
  required bool onHold,
  String topic = IsometrikCallController.holdDataTopic,
}) => DataReceivedEvent(
  participant: from,
  data: utf8.encode(jsonEncode(<String, Object>{'onHold': onHold})),
  topic: topic,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final sdk = IsometrikCallSdk.instance;
  final platform = _FakePlatform();

  setUpAll(() => IsometrikFlutterCallPlatform.instance = platform);

  setUp(() {
    sdk.debugMeetingRepository = IsometrikMeetingRepository(
      IsometrikHttpClient(
        baseUrl: 'https://api.example.test',
        meetingHeaders: () => <String, String>{},
        authHeaders: () => <String, String>{},
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      ),
    );
    sdk.session.deviceId = 'dev-1';
    sdk.meetingRouterContext.currentUserId = 'me';
  });

  IsometrikCallController call(String mid, {String peerName = 'Ana'}) =>
      IsometrikCallController(
        sdk: sdk,
        meetingId: mid,
        peerName: peerName,
        isOutgoing: true,
      );

  group('controller', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.linux);
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    test('hold needs a connected call; resume restores', () async {
      final c = call('hold-1');
      await c.setHold(true);
      expect(c.isOnHold, isFalse, reason: 'not connected yet');

      c
        ..debugMarkConnected()
        ..debugMediaUp = true;
      expect(c.canHold, isTrue);
      await c.toggleMute();
      await c.setHold(true);
      expect(c.isOnHold, isTrue);
      // Hold does not touch the user's own mute choice.
      expect(c.isMuted, isTrue);

      await c.toggleHold();
      expect(c.isOnHold, isFalse);
      expect(c.isMuted, isTrue);
      c.dispose();
    });

    test('the other side holds and resumes; leaving clears it', () async {
      final room = Room();
      final c = call('hold-2')..debugAttachRoom(room);
      final ana = await _peer(room, 'ana');
      room.events.emit(ParticipantConnectedEvent(participant: ana));
      await _settle();
      expect(c.isRemoteOnHold, isFalse);

      // Other topics and bad payloads are ignored.
      room.events.emit(_holdEvent(ana, onHold: true, topic: 'chat'));
      room.events.emit(
        DataReceivedEvent(
          participant: ana,
          data: utf8.encode('not json'),
          topic: IsometrikCallController.holdDataTopic,
        ),
      );
      await _settle();
      expect(c.isRemoteOnHold, isFalse);

      room.events.emit(_holdEvent(ana, onHold: true));
      await _settle();
      expect(c.isParticipantOnHold('ana'), isTrue);
      expect(c.isRemoteOnHold, isTrue);

      room.events.emit(_holdEvent(ana, onHold: false));
      await _settle();
      expect(c.isRemoteOnHold, isFalse);

      room.events.emit(_holdEvent(ana, onHold: true));
      await _settle();
      room.events.emit(ParticipantDisconnectedEvent(participant: ana));
      await _settle();
      expect(c.isParticipantOnHold('ana'), isFalse);
      c.dispose();
    });
  });

  group('call page', () {
    // Neither iOS nor Android: no CallKit, AudioSwitch, foreground service
    // or screen share.
    final desktop = TargetPlatformVariant.only(TargetPlatform.linux);

    Future<IsometrikCallController> pumpCall(
      WidgetTester tester, {
      required String mid,
      IsometrikCallPageConfig config = const IsometrikCallPageConfig(),
    }) async {
      tester.view.physicalSize = const Size(1170, 2532);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final controller = call(mid);
      await tester.pumpWidget(
        MaterialApp(
          home: IsometrikCallPage(controller: controller, config: config),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      return controller;
    }

    Future<void> finish(WidgetTester tester, IsometrikCallController c) async {
      await tester.pumpWidget(const SizedBox());
      c.dispose();
      await tester.pump(const Duration(seconds: 1));
    }

    testWidgets('More menu: hold the call, then resume', (tester) async {
      final c = await pumpCall(tester, mid: 'page-hold-1');
      c
        ..debugMarkConnected()
        ..debugMediaUp = true;
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.bySemanticsLabel('More options'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Hold call'), findsOneWidget);
      // No screen share on this platform.
      expect(find.text('Share screen'), findsNothing);

      await tester.tap(find.text('Hold call'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(c.isOnHold, isTrue);
      expect(find.text('Call on hold'), findsOneWidget);

      // The menu now offers Resume.
      await tester.tap(find.bySemanticsLabel('More options'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Resume call'), findsOneWidget);
      await tester.tapAt(const Offset(20, 300)); // dismiss
      await tester.pump(const Duration(milliseconds: 400));

      await tester.tap(find.text('Resume'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(c.isOnHold, isFalse);
      expect(find.text('Call on hold'), findsNothing);
      expect(tester.takeException(), isNull);
      await finish(tester, c);
    }, variant: desktop);

    testWidgets('hold is disabled until the call connects', (tester) async {
      final c = await pumpCall(tester, mid: 'page-hold-2');
      await tester.tap(find.bySemanticsLabel('More options'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('Hold call'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(c.isOnHold, isFalse);
      expect(tester.takeException(), isNull);
      await finish(tester, c);
    }, variant: desktop);

    testWidgets('no menu entries: no More button', (tester) async {
      final c = await pumpCall(
        tester,
        mid: 'page-hold-3',
        config: const IsometrikCallPageConfig(showHoldButton: false),
      );
      expect(find.bySemanticsLabel('More options'), findsNothing);
      expect(find.bySemanticsLabel('End call'), findsOneWidget);
      await finish(tester, c);
    }, variant: desktop);
  });
}
