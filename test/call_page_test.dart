import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _FakePlatform extends IsometrikFlutterCallPlatform
    with MockPlatformInterfaceMixin {
  final events$ = StreamController<Map<String, dynamic>>.broadcast();
  final List<String> calls = <String>[];

  @override
  Stream<Map<String, dynamic>> events() => events$.stream;

  List<Map<Object?, Object?>> routes = <Map<Object?, Object?>>[];

  @override
  Future<List<Map<Object?, Object?>>> getAudioRoutes() async => routes;

  @override
  Future<void> setAudioRoute(String routeId) async =>
      calls.add('route:$routeId');

  @override
  Future<void> startCallTone({
    required String tone,
    bool speaker = false,
  }) async => calls.add('tone:$tone');

  @override
  Future<void> stopCallTone({bool restoreAudioMode = false}) async =>
      calls.add('stopTone');
}

void main() {
  late _FakePlatform platform;
  final sdk = IsometrikCallSdk.instance;

  setUp(() {
    platform = _FakePlatform();
    IsometrikFlutterCallPlatform.instance = platform;
  });

  // Neither iOS nor Android: no CallKit, AudioSwitch or foreground service.
  final desktop = TargetPlatformVariant.only(TargetPlatform.linux);

  Future<IsometrikCallController> pumpCall(
    WidgetTester tester, {
    required String peerName,
    bool group = false,
    bool video = false,
    IsometrikCallPageConfig config = const IsometrikCallPageConfig(),
  }) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final controller = IsometrikCallController(
      sdk: sdk,
      meetingId: 'page-${peerName.hashCode}',
      peerName: peerName,
      isOutgoing: true,
      hasVideo: video,
      isGroupCall: group,
      members: group
          ? <IsometrikCallMember>[
              IsometrikCallMember(memberId: 'a', memberName: 'Ana'),
              IsometrikCallMember(memberId: 'b', memberName: 'Bob'),
            ]
          : const <IsometrikCallMember>[],
    );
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

  Future<(IsometrikCallController, GlobalKey<NavigatorState>)> pumpCallRoute(
    WidgetTester tester, {
    required String peerName,
  }) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final controller = IsometrikCallController(
      sdk: sdk,
      meetingId: 'route-${peerName.hashCode}',
      peerName: peerName,
      isOutgoing: true,
    );
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        home: const Scaffold(body: Text('Home')),
      ),
    );
    unawaited(
      IsometrikCallPage.show(nav.currentContext!, controller: controller),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(IsometrikCallPage), findsOneWidget);
    return (controller, nav);
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  final floatingWindow = find.byWidgetPredicate(
    (w) => w.runtimeType.toString() == '_MinimizedCallWindow',
  );

  Widget chatPage() => const Scaffold(body: Center(child: Text('Chat')));

  testWidgets(
    'chat opened over a live call: call moves to floating window',
    (tester) async {
      final (c, nav) = await pumpCallRoute(tester, peerName: 'Dana');
      unawaited(
        nav.currentState!.push(
          MaterialPageRoute<void>(builder: (_) => chatPage()),
        ),
      );
      await settle(tester);

      expect(find.text('Chat'), findsOneWidget);
      expect(c.isMinimized, isTrue);
      // The hidden call route is gone; the floating window took over.
      expect(find.byType(IsometrikCallPage), findsNothing);
      expect(floatingWindow, findsOneWidget);

      // Tapping the window brings the call back over the chat.
      await tester.tap(floatingWindow);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(IsometrikCallPage), findsOneWidget);
      expect(c.isMinimized, isFalse);
      expect(tester.takeException(), isNull);
      await finish(tester, c);
    },
    variant: desktop,
  );

  testWidgets(
    'app navigation removes the call page: floating window shows',
    (tester) async {
      final (c, nav) = await pumpCallRoute(tester, peerName: 'Eli');
      unawaited(
        nav.currentState!.pushAndRemoveUntil(
          MaterialPageRoute<void>(builder: (_) => chatPage()),
          (_) => false,
        ),
      );
      await settle(tester);

      expect(find.text('Chat'), findsOneWidget);
      expect(find.byType(IsometrikCallPage), findsNothing);
      expect(c.isMinimized, isTrue);
      expect(floatingWindow, findsOneWidget);
      expect(tester.takeException(), isNull);
      await finish(tester, c);
    },
    variant: desktop,
  );

  testWidgets('sheets over the call page do not minimize it', (tester) async {
    final (c, nav) = await pumpCallRoute(tester, peerName: 'Fay');
    unawaited(
      showModalBottomSheet<void>(
        context: nav.currentContext!,
        builder: (_) => const SizedBox(height: 200, child: Text('Sheet')),
      ),
    );
    await settle(tester);
    expect(find.text('Sheet'), findsOneWidget);
    expect(c.isMinimized, isFalse);
    expect(find.byType(IsometrikCallPage), findsOneWidget);
    expect(floatingWindow, findsNothing);
    await finish(tester, c);
  }, variant: desktop);

  testWidgets('minimizeWhenHidden: false keeps the old behaviour', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final c = IsometrikCallController(
      sdk: sdk,
      meetingId: 'route-off',
      peerName: 'Gus',
      isOutgoing: true,
    );
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: nav, home: const Text('Home')),
    );
    unawaited(
      IsometrikCallPage.show(
        nav.currentContext!,
        controller: c,
        config: const IsometrikCallPageConfig(minimizeWhenHidden: false),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    unawaited(
      nav.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => chatPage()),
      ),
    );
    await settle(tester);
    expect(c.isMinimized, isFalse);
    expect(floatingWindow, findsNothing);
    await finish(tester, c);
  }, variant: desktop);

  testWidgets('outgoing 1:1 voice call: name, status and controls', (
    tester,
  ) async {
    final c = await pumpCall(tester, peerName: 'Ana Lopez');
    expect(find.text('Ana Lopez'), findsWidgets);
    expect(find.text('Calling…'), findsOneWidget);
    expect(find.bySemanticsLabel('End call'), findsOneWidget);
    expect(find.bySemanticsLabel('Mute'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await finish(tester, c);
  }, variant: desktop);

  testWidgets('group call header and localized strings', (tester) async {
    final c = await pumpCall(
      tester,
      peerName: 'Design team',
      group: true,
      config: const IsometrikCallPageConfig(
        strings: IsometrikCallStrings(calling: 'Appel…', endCall: 'Raccrocher'),
      ),
    );
    expect(find.text('Design team'), findsWidgets);
    expect(find.text('Appel…'), findsOneWidget);
    expect(find.bySemanticsLabel('Raccrocher'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await finish(tester, c);
  }, variant: desktop);

  testWidgets('ringing plays ringback; ending stops it', (tester) async {
    final c = await pumpCall(tester, peerName: 'Cara');
    // The caller hears ringback as soon as the call is placed.
    expect(c.status, IsometrikCallStatus.calling);
    expect(platform.calls, <String>['tone:ringback']);
    sdk.meetingRouterContext.currentUserId = 'me';
    sdk.meetingRouter.bind(sdk.mqtt);
    sdk.mqtt.handlePayload(
      Uint8List.fromList(
        utf8.encode(
          jsonEncode(<String, dynamic>{
            'action': 'messagePublished',
            'meetingId': c.meetingId,
            'senderId': 'peer',
            'body': 'callRinging',
          }),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(c.status, IsometrikCallStatus.ringing);
    // "Ringing" from the other phone keeps the same tone going.
    expect(platform.calls.where((c) => c == 'tone:ringback'), hasLength(1));
    expect(platform.calls, isNot(contains('stopTone')));
    await finish(tester, c);
    expect(platform.calls.last, 'stopTone');
  }, variant: desktop);

  testWidgets('group call: participants sheet with "Add people"', (
    tester,
  ) async {
    final c = await pumpCall(
      tester,
      peerName: 'Team',
      group: true,
      config: const IsometrikCallPageConfig(allowAddParticipants: true),
    );
    await tester.tap(find.bySemanticsLabel('Participants'));
    await tester.pump(const Duration(milliseconds: 600));
    // Nobody has joined the room yet.
    expect(find.text('0 connected'), findsOneWidget);
    expect(find.text('Add people'), findsWidgets);
    expect(tester.takeException(), isNull);
    await finish(tester, c);
  }, variant: desktop);

  testWidgets('headset connected: audio button opens the output picker', (
    tester,
  ) async {
    platform.routes = <Map<Object?, Object?>>[
      <Object?, Object?>{
        'id': 'earpiece',
        'name': 'Phone',
        'type': 'receiver',
        'selected': false,
      },
      <Object?, Object?>{
        'id': 'speaker',
        'name': 'Speaker',
        'type': 'speaker',
        'selected': false,
      },
      <Object?, Object?>{
        'id': 'bt',
        'name': 'Pixel Buds',
        'type': 'bluetooth',
        'selected': true,
      },
    ];
    final c = await pumpCall(tester, peerName: 'Dev');
    await c.refreshAudioRoutes();
    await tester.pump(const Duration(milliseconds: 100));
    expect(c.hasExternalAudioDevice, isTrue);
    await tester.tap(find.bySemanticsLabel('Audio output'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Pixel Buds'), findsWidgets);
    expect(find.text('Speaker'), findsWidgets);
    // Picking Speaker moves the call off the headset.
    await tester.tap(find.text('Speaker').last);
    await tester.pump(const Duration(milliseconds: 400));
    expect(c.isSpeaker, isTrue);
    expect(c.selectedAudioRoute?.id, 'speaker');
    expect(platform.calls, contains('route:speaker'));
    expect(tester.takeException(), isNull);
    await finish(tester, c);
  }, variant: desktop);

  test('timer: direct listeners tick every second, stateChanges does not', () {
    fakeAsync((async) {
      final c = IsometrikCallController(
        sdk: sdk,
        meetingId: 'tick-1',
        peerName: 'Eve',
        isOutgoing: true,
      );
      var direct = 0;
      var state = 0;
      c.addListener(() => direct++);
      c.stateChanges.addListener(() => state++);
      c.debugMarkConnected();
      async.flushMicrotasks();
      final directAfterConnect = direct;
      final stateAfterConnect = state;
      expect(stateAfterConnect, greaterThan(0));
      async.elapse(const Duration(seconds: 3));
      expect(direct - directAfterConnect, 3);
      expect(state, stateAfterConnect);
      c.dispose();
      async.flushTimers();
    });
  });
}
