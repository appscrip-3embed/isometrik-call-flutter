import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call_method_channel.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _BarePlatform extends IsometrikFlutterCallPlatform
    with MockPlatformInterfaceMixin {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('isometrik_flutter_call');
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          switch (call.method) {
            case 'canMakeOutgoingCall':
            case 'wasCallKitReportedNatively':
              return true;
            case 'getAudioRoutes':
              return <Object?>[
                <Object?, Object?>{
                  'id': 'speaker',
                  'name': 'Speaker',
                  'type': 'speaker',
                  'selected': true,
                },
              ];
            case 'requestRuntimePermissions':
              return <Object?, Object?>{
                'microphoneGranted': true,
                'cameraGranted': false,
              };
            case 'getIosPushKitDiagnostics':
              return <Object?>[
                <Object?, Object?>{'incomingPath': 'call_event'},
              ];
          }
          return null;
        });
    IsometrikFlutterCallPlatform.instance = MethodChannelIsometrikFlutterCall();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('facade forwards every call to the method channel', () async {
    final native = IsometrikFlutterCall();
    await native.updateUserSession(userId: 'u1', userToken: 't');
    await native.registerForVoipPushes();
    await native.reportIncomingCall(
      callerName: 'Ana',
      callId: 'm1',
      hasVideo: true,
    );
    await native.startOutgoingCall(
      callee: IsometrikCallDisplayUser(userId: 'u2', userName: 'Bob'),
      callId: 'm2',
    );
    await native.endCurrentCall(
      callId: 'm2',
      reason: IsometrikNativeEndReason.answeredElsewhere,
    );
    await native.setMute(true);
    await native.setSpeaker(false);
    await native.reportOutgoingCallConnected();
    await native.scheduleHangup(seconds: 30);
    await native.cancelScheduledHangup();
    await native.startCallTone(IsometrikCallTone.ended, speaker: true);
    await native.stopCallTone();
    await native.startOngoingCallService(title: 'Ana', hasVideo: true);
    await native.stopOngoingCallService();
    expect(await native.canMakeOutgoingCall(), isTrue);
    expect(await native.wasCallKitReportedNatively(), isTrue);
    expect((await native.getAudioRoutes()).single.id, 'speaker');
    final perms = await native.requestRuntimePermissions(
      requestMicrophone: true,
      requestCamera: true,
    );
    expect(perms['microphoneGranted'], isTrue);
    expect(
      (await native.getIosPushKitDiagnostics()).single['incomingPath'],
      'call_event',
    );

    final methods = calls.map((c) => c.method).toList();
    expect(
      methods,
      containsAllInOrder(<String>[
        'updateUserSession',
        'registerForVoipPushes',
        'reportIncomingCall',
        'startOutgoingCall',
        'endCurrentCall',
        'setMute',
        'setSpeaker',
        'reportOutgoingCallConnected',
        'scheduleHangup',
        'cancelScheduledHangup',
        'startCallTone',
        'stopCallTone',
        'startOngoingCallService',
        'stopOngoingCallService',
      ]),
    );
    final end = calls.firstWhere((c) => c.method == 'endCurrentCall');
    expect(end.arguments, <String, dynamic>{
      'callId': 'm2',
      'reason': 'answeredElsewhere',
    });
  });

  test('best-effort calls swallow a missing native implementation', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    final native = IsometrikFlutterCall();
    await native.startCallTone(IsometrikCallTone.ringback);
    await native.stopCallTone();
    await native.startOngoingCallService(title: 'x', hasVideo: false);
    await native.stopOngoingCallService();
  });

  test('platform interface defaults throw UnimplementedError', () async {
    final p = _BarePlatform();
    final futures = <Future<Object?> Function()>[
      () => p.initialize(const <String, dynamic>{}),
      () => p.registerForVoipPushes(),
      () => p.endCurrentCall(),
      () => p.startCallTone(tone: 'busy'),
      () => p.stopCallTone(),
      () => p.startOngoingCallService(title: 't', hasVideo: false),
      () => p.stopOngoingCallService(),
      () => p.setMute(true),
      () => p.getAudioRoutes(),
      () => p.scheduleHangup(seconds: 1),
    ];
    for (final f in futures) {
      expect(f, throwsUnimplementedError);
    }
  });
}
