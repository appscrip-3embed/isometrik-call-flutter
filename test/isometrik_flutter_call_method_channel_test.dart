import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call_method_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final MethodChannelIsometrikFlutterCall platform =
      MethodChannelIsometrikFlutterCall();
  const MethodChannel channel = MethodChannel('isometrik_flutter_call');
  final List<MethodCall> log = <MethodCall>[];

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (MethodCall methodCall) async {
          log.add(methodCall);
          return null;
        });
  });

  tearDown(() {
    log.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('initialize delegates to method channel', () async {
    await platform.initialize(<String, dynamic>{'projectId': 'test-project'});
    expect(log.single.method, 'initialize');
    expect(log.single.arguments, <String, dynamic>{
      'projectId': 'test-project',
    });
  });

  test('wasCallKitReportedNatively delegates to method channel', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (MethodCall methodCall) async {
          log.add(methodCall);
          return true;
        });
    final v = await platform.wasCallKitReportedNatively();
    expect(v, isTrue);
    expect(log.single.method, 'wasCallKitReportedNatively');
  });

  test(
    'Android in-app incoming screen: answer and silent notification',
    () async {
      // Native returns null (older plugin): not handled, Dart answers itself.
      expect(await platform.answerIncomingCall(callId: 'm2'), isFalse);
      await platform.setInAppIncomingUi(enabled: true);
      expect(log.map((c) => c.method), <String>[
        'answerIncomingCall',
        'setInAppIncomingUi',
      ]);
      expect(log.first.arguments, <String, dynamic>{'callId': 'm2'});
      expect(log.last.arguments, <String, dynamic>{'enabled': true});

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            channel,
            (MethodCall methodCall) async => true,
          );
      expect(await platform.answerIncomingCall(callId: 'm2'), isTrue);
    },
  );

  test('endCurrentCall sends the call id and reason', () async {
    await platform.endCurrentCall(callId: 'm1', reason: 'unanswered');
    expect(log.single.method, 'endCurrentCall');
    expect(log.single.arguments, <String, dynamic>{
      'callId': 'm1',
      'reason': 'unanswered',
    });
  });

  test('call tones', () async {
    await platform.startCallTone(tone: 'busy', speaker: true);
    await platform.stopCallTone(restoreAudioMode: true);
    expect(log.map((c) => c.method), <String>['startCallTone', 'stopCallTone']);
    expect(log.first.arguments, <String, dynamic>{
      'tone': 'busy',
      'speaker': true,
    });
    expect(log.last.arguments, <String, dynamic>{'restoreAudioMode': true});
  });

  test('ongoing call service', () async {
    await platform.startOngoingCallService(
      title: 'Ana',
      hasVideo: false,
      connectedAtMillis: 42,
      callId: 'm1',
    );
    await platform.stopOngoingCallService();
    expect(log.first.arguments, <String, dynamic>{
      'title': 'Ana',
      'hasVideo': false,
      'connectedAtMillis': 42,
      'callId': 'm1',
    });
    expect(log.last.method, 'stopOngoingCallService');
  });
}
