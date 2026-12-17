// Speaker ↔ earpiece ↔ headset switching on audio calls.
//
// LiveKit is not running here: [IsometrikCallController.debugSetSpeakerOutputPreferred]
// records what the controller asks LiveKit for, and a fake platform stands in
// for the native plugin (route lists, `setSpeaker`, `setAudioRoute`, events).
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _FakePlatform extends IsometrikFlutterCallPlatform
    with MockPlatformInterfaceMixin {
  final events$ = StreamController<Map<String, dynamic>>.broadcast();

  /// Native calls the controller made, e.g. `speaker:true`, `route:bt`.
  final List<String> calls = <String>[];

  List<Map<Object?, Object?>> routes = <Map<Object?, Object?>>[];

  @override
  Stream<Map<String, dynamic>> events() => events$.stream;

  @override
  Future<List<Map<Object?, Object?>>> getAudioRoutes() async => routes;

  @override
  Future<void> setAudioRoute(String routeId) async =>
      calls.add('route:$routeId');

  @override
  Future<void> setSpeaker(bool isSpeakerOn) async =>
      calls.add('speaker:$isSpeakerOn');

  @override
  Future<void> startCallTone({
    required String tone,
    bool speaker = false,
  }) async {}

  @override
  Future<void> stopCallTone({bool restoreAudioMode = false}) async {}

  void emit(String type, Map<String, dynamic> payload) =>
      events$.add(<String, dynamic>{'type': type, 'payload': payload});
}

Map<Object?, Object?> _route(
  String id,
  String type, {
  bool selected = false,
  String? name,
}) => <Object?, Object?>{
  'id': id,
  'name': name ?? id,
  'type': type,
  'selected': selected,
};

/// Earpiece + speaker, with [selected] ticked.
List<Map<Object?, Object?>> _phoneOnly(String selected) => [
  _route('earpiece', 'receiver', selected: selected == 'earpiece'),
  _route('speaker', 'speaker', selected: selected == 'speaker'),
];

/// Earpiece + speaker + Bluetooth buds, with [selected] ticked.
List<Map<Object?, Object?>> _withBuds(String selected) => [
  ..._phoneOnly(selected),
  _route('bt', 'bluetooth', name: 'Pixel Buds', selected: selected == 'bt'),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // One instance for the file: the SDK caches the native event stream of the
  // first platform it sees.
  final platform = _FakePlatform();
  IsometrikFlutterCallPlatform.instance = platform;
  late List<(bool, bool)> liveKit;
  final sdk = IsometrikCallSdk.instance;
  final mobile = TargetPlatformVariant(<TargetPlatform>{
    TargetPlatform.iOS,
    TargetPlatform.android,
  });
  const settle = Duration(milliseconds: 1500);

  setUpAll(() {
    // Android init touches flutter_webrtc's device list.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('FlutterWebRTC.Method'), (
          call,
        ) async {
          // Only the device list is asked for (enumerateDevices / getSources).
          return <String, dynamic>{'sources': <dynamic>[]};
        });
  });

  setUp(() {
    IsometrikFlutterCallPlatform.instance = platform;
    platform.calls.clear();
    liveKit = <(bool, bool)>[];
    IsometrikCallController.audioRouteSettleTime = settle;
    IsometrikCallController.debugSetSpeakerOutputPreferred =
        (preferred, force) async => liveKit.add((preferred, force));
  });

  Future<IsometrikCallController> startCall(
    WidgetTester tester, {
    List<Map<Object?, Object?>>? routes,
    bool video = false,
  }) async {
    platform.routes = routes ?? _phoneOnly('earpiece');
    final c = IsometrikCallController(
      sdk: sdk,
      meetingId: 'route-${DateTime.now().microsecondsSinceEpoch}',
      peerName: 'Ana',
      isOutgoing: true,
      hasVideo: video,
    )..debugMediaUp = true;
    await tester.pump();
    await c.refreshAudioRoutes();
    await tester.pump();
    return c;
  }

  Future<void> endCall(WidgetTester tester, IsometrikCallController c) async {
    c.dispose();
    await tester.pump(const Duration(seconds: 2));
  }

  /// Native reports the OS route changed (as iOS does on every route change).
  Future<void> nativeReports(
    WidgetTester tester,
    List<Map<Object?, Object?>> routes, {
    bool? speakerOn,
  }) async {
    platform.routes = routes;
    if (speakerOn != null) {
      platform.emit('speakerUpdated', <String, dynamic>{
        'isSpeakerOn': speakerOn,
      });
    }
    platform.emit('audioRoutesChanged', <String, dynamic>{'routes': routes});
    await tester.pump();
  }

  /// The OS finishes the switch on [routes]; the settle window then ends and
  /// the controller re-reads the route.
  Future<void> settleOn(
    WidgetTester tester,
    List<Map<Object?, Object?>> routes,
  ) async {
    platform.routes = routes;
    await tester.pump(settle);
    await tester.pump();
  }

  bool onIos() => defaultTargetPlatform == TargetPlatform.iOS;

  testWidgets(
    'audio call starts on the earpiece; LiveKit told before connect',
    (tester) async {
      final c = await startCall(tester);
      expect(c.isSpeaker, isFalse);
      expect(liveKit.first, (false, false));
      await endCall(tester, c);
    },
    variant: mobile,
  );

  testWidgets('video call still starts on the speaker', (tester) async {
    final c = await startCall(
      tester,
      video: true,
      routes: _phoneOnly('speaker'),
    );
    expect(c.isSpeaker, isTrue);
    expect(liveKit.first, (true, true));
    await endCall(tester, c);
  }, variant: mobile);

  testWidgets('toggle speaker on and off: LiveKit forced, native told', (
    tester,
  ) async {
    final c = await startCall(tester);
    liveKit.clear();
    platform.calls.clear();

    await c.toggleSpeaker();
    expect(c.isSpeaker, isTrue);
    expect(liveKit, [(true, true)]);
    expect(platform.calls, ['speaker:true']);
    expect(c.selectedAudioRoute?.id, 'speaker');

    await settleOn(tester, _phoneOnly('speaker'));
    await c.toggleSpeaker();
    expect(c.isSpeaker, isFalse);
    expect(liveKit.last, (false, false));
    expect(platform.calls.last, 'speaker:false');
    expect(c.selectedAudioRoute?.id, 'earpiece');
    await endCall(tester, c);
  }, variant: mobile);

  testWidgets('stale OS reports right after a toggle do not flip it back', (
    tester,
  ) async {
    final c = await startCall(tester);
    await c.toggleSpeaker();
    liveKit.clear();

    // Mid-switch report still says earpiece.
    await nativeReports(tester, _phoneOnly('earpiece'), speakerOn: false);
    expect(c.isSpeaker, isTrue);
    expect(c.selectedAudioRoute?.id, 'speaker');
    expect(liveKit, isEmpty, reason: 'stale value must not reach LiveKit');

    // The OS settles on the speaker; the re-read at the end agrees.
    await settleOn(tester, _phoneOnly('speaker'));
    expect(c.isSpeaker, isTrue);
    expect(liveKit, isEmpty);
    await endCall(tester, c);
  }, variant: mobile);

  testWidgets('route changed outside the app (Control Center) is followed', (
    tester,
  ) async {
    final c = await startCall(tester);
    await c.toggleSpeaker();
    await settleOn(tester, _phoneOnly('speaker'));
    liveKit.clear();

    await nativeReports(tester, _phoneOnly('earpiece'), speakerOn: false);
    expect(c.isSpeaker, isFalse);
    expect(c.selectedAudioRoute?.id, 'earpiece');
    // Only iOS sends `speakerUpdated` for OS changes, and then LiveKit must
    // stop forcing the speaker.
    if (onIos()) expect(liveKit, [(false, false)]);
    await endCall(tester, c);
  }, variant: mobile);

  testWidgets(
    'headset connected: pick Speaker, then the buds, then the phone',
    (tester) async {
      final c = await startCall(tester, routes: _withBuds('bt'));
      expect(c.hasExternalAudioDevice, isTrue);
      expect(c.isSpeaker, isFalse);
      liveKit.clear();
      platform.calls.clear();

      IsometrikAudioRoute route(String id) =>
          c.audioRoutes.firstWhere((r) => r.id == id);

      // Speaker must beat the connected headset: LiveKit forced.
      await c.selectAudioRoute(route('speaker'));
      expect(c.isSpeaker, isTrue);
      expect(liveKit, [(true, true)]);
      expect(platform.calls, ['route:speaker']);
      expect(c.selectedAudioRoute?.id, 'speaker');
      // A stale "still on the buds" report is ignored.
      await nativeReports(tester, _withBuds('bt'), speakerOn: false);
      expect(c.isSpeaker, isTrue);
      expect(c.selectedAudioRoute?.id, 'speaker');
      await settleOn(tester, _withBuds('speaker'));

      // Back to the buds.
      await c.selectAudioRoute(route('bt'));
      expect(c.isSpeaker, isFalse);
      expect(liveKit.last, (false, false));
      expect(platform.calls.last, 'route:bt');
      expect(c.selectedAudioRoute?.id, 'bt');
      await settleOn(tester, _withBuds('bt'));

      // Earpiece while the buds stay connected: the native layer must pin it
      // (Android used to send this to an inactive AudioSwitch).
      await c.selectAudioRoute(route('earpiece'));
      expect(c.isSpeaker, isFalse);
      expect(platform.calls.last, 'route:earpiece');
      expect(c.selectedAudioRoute?.id, 'earpiece');
      await settleOn(tester, _withBuds('earpiece'));
      expect(c.selectedAudioRoute?.id, 'earpiece');
      await endCall(tester, c);
    },
    variant: mobile,
  );

  testWidgets('wired headset: switch to Speaker and back', (tester) async {
    List<Map<Object?, Object?>> wired(String selected) => [
      _route('speaker', 'speaker', selected: selected == 'speaker'),
      _route('wired-headset', 'wired', selected: selected == 'wired-headset'),
    ];
    final c = await startCall(tester, routes: wired('wired-headset'));
    liveKit.clear();
    platform.calls.clear();

    await c.selectAudioRoute(
      c.audioRoutes.firstWhere((r) => r.id == 'speaker'),
    );
    expect(c.isSpeaker, isTrue);
    expect(liveKit.last, (true, true));
    await settleOn(tester, wired('speaker'));
    expect(c.isSpeaker, isTrue);

    await c.selectAudioRoute(
      c.audioRoutes.firstWhere((r) => r.id == 'wired-headset'),
    );
    expect(c.isSpeaker, isFalse);
    expect(liveKit.last, (false, false));
    expect(platform.calls.last, 'route:wired-headset');
    await endCall(tester, c);
  }, variant: mobile);

  testWidgets('buds connected mid-call take over from the speaker', (
    tester,
  ) async {
    final c = await startCall(tester);
    await c.toggleSpeaker();
    await settleOn(tester, _phoneOnly('speaker'));
    expect(c.isSpeaker, isTrue);
    liveKit.clear();
    platform.calls.clear();

    // Forced speaker keeps playing on the phone; the SDK moves to the buds.
    await nativeReports(tester, _withBuds('speaker'));
    expect(c.isSpeaker, isFalse);
    expect(liveKit, [(false, false)]);
    expect(platform.calls, ['route:bt']);
    expect(c.selectedAudioRoute?.id, 'bt');
    await endCall(tester, c);
  }, variant: mobile);

  testWidgets('quick repeated toggles all land', (tester) async {
    final c = await startCall(tester);
    for (var i = 0; i < 5; i++) {
      await c.toggleSpeaker();
      // A stale report between taps.
      await nativeReports(
        tester,
        _phoneOnly(c.isSpeaker ? 'earpiece' : 'speaker'),
        speakerOn: !c.isSpeaker,
      );
    }
    expect(c.isSpeaker, isTrue);
    expect(liveKit.last, (true, true));
    await endCall(tester, c);
  }, variant: mobile);
}
