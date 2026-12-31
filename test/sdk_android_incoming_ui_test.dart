import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call_platform_interface.dart';
import 'package:isometrik_flutter_call/src/api/isometrik_http_client.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

/// Android native, as far as these flows need it: answering and ending echo
/// the events the plugin sends.
class _FakeAndroid extends IsometrikFlutterCallPlatform
    with MockPlatformInterfaceMixin {
  final List<String> calls = <String>[];
  final StreamController<Map<String, dynamic>> nativeEvents =
      StreamController<Map<String, dynamic>>.broadcast();

  void emit(String type, Map<String, dynamic> payload) =>
      nativeEvents.add(<String, dynamic>{'type': type, 'payload': payload});

  @override
  Stream<Map<String, dynamic>> events() => nativeEvents.stream;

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
  Future<void> scheduleHangup({required double seconds}) async {}

  @override
  Future<void> cancelScheduledHangup() async {}

  @override
  Future<void> startIncomingRinger({bool inCall = false}) async =>
      calls.add('dartRinger');

  @override
  Future<void> stopIncomingRinger() async {}

  @override
  Future<void> setInAppIncomingUi({required bool enabled}) async =>
      calls.add('inAppUi($enabled)');

  @override
  Future<bool> answerIncomingCall({required String callId}) async {
    calls.add('answer($callId)');
    emit('callAnswered', <String, dynamic>{'callId': callId});
    return true;
  }

  @override
  Future<void> endCurrentCall({String? callId, String reason = 'local'}) async {
    calls.add('end($callId, $reason)');
    emit('callEnded', <String, dynamic>{'callId': callId, 'reason': reason});
  }
}

Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

IsometrikMeeting _incoming(String id) =>
    IsometrikMeeting.fromJson(<String, dynamic>{
      'meetingId': id,
      'createdBy': 'caller',
      'initiatorName': 'Alice',
      'customType': 'AudioCall',
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final sdk = IsometrikCallSdk.instance;
  final platform = _FakeAndroid();
  final shown = <IsometrikIncomingCall>[];
  final requests = <String>[];
  Completer<void>? holdAccept;

  setUpAll(() {
    IsometrikFlutterCallPlatform.instance = platform;
    sdk.attachMeetingRouterToMqtt();
    sdk.enableAutoCallHandling(
      onShowCallPage: (_) {},
      onShowIncomingCall: shown.add,
    );
  });

  setUp(() {
    WidgetsBinding.instance.handleAppLifecycleStateChanged(
      AppLifecycleState.resumed,
    );
    shown.clear();
    requests.clear();
    platform.calls.clear();
    sdk.debugMeetingRepository = IsometrikMeetingRepository(
      IsometrikHttpClient(
        baseUrl: 'https://api.example.test',
        meetingHeaders: () => <String, String>{},
        authHeaders: () => <String, String>{},
        httpClient: MockClient((req) async {
          requests.add(req.url.path);
          // Accept fails: the test only checks that it was sent.
          if (req.url.path.endsWith('/accept')) {
            await holdAccept?.future;
            return http.Response('', 400);
          }
          return http.Response('{}', 200);
        }),
      ),
    );
    sdk.session.deviceId = 'dev-1';
    sdk.meetingRouterContext
      ..currentUserId = 'me'
      ..callDetailsMeetingId = null
      ..nativeCallActive = false
      ..outgoingCallPending = false;
  });

  test(
    'a ringing call shows the in-app screen; native keeps ringing',
    () async {
      await sdk.reportIncomingCallFromMeeting(_incoming('U-1'));
      expect(shown.single.meetingId, 'U-1');
      expect(shown.single.callerName, 'Alice');
      expect(sdk.inAppIncomingCall.value?.meetingId, 'U-1');
      expect(platform.calls, contains('incoming(U-1)'));
      // Silent notification while in front; no second (Dart) ringtone.
      expect(platform.calls, contains('inAppUi(true)'));
      expect(platform.calls, isNot(contains('dartRinger')));

      await sdk.declineInAppIncomingCall('U-1');
      await _settle();
    },
  );

  test('Answer on the screen goes through native, then accepts', () async {
    await sdk.reportIncomingCallFromMeeting(_incoming('U-2'));
    await sdk.answerInAppIncomingCall('U-2');
    await _settle();
    expect(platform.calls, contains('answer(U-2)'));
    expect(sdk.inAppIncomingCall.value, isNull);
    expect(requests, contains('/meetings/v1/accept'));
  });

  test('Decline on the screen stops native ringing and rejects', () async {
    await sdk.reportIncomingCallFromMeeting(_incoming('U-3'));
    await sdk.declineInAppIncomingCall('U-3');
    await _settle();
    expect(platform.calls, contains('end(U-3, local)'));
    expect(sdk.inAppIncomingCall.value, isNull);
    expect(requests, contains('/meetings/v1/reject'));
  });

  test('Answer from the notification closes the in-app screen', () async {
    await sdk.reportIncomingCallFromMeeting(_incoming('U-4'));
    expect(sdk.inAppIncomingCall.value?.meetingId, 'U-4');
    holdAccept = Completer<void>();
    platform.emit('callAnswered', <String, dynamic>{'callId': 'U-4'});
    await _settle();
    // Closed at once, not only when the accept request finishes.
    expect(requests, contains('/meetings/v1/accept'));
    expect(sdk.inAppIncomingCall.value, isNull);
    holdAccept!.complete();
    holdAccept = null;
    await _settle();
  });

  test('no answer (native timer) closes the in-app screen', () async {
    await sdk.reportIncomingCallFromMeeting(_incoming('U-5'));
    platform.emit('callEnded', <String, dynamic>{
      'callId': 'U-5',
      'reason': 'unanswered',
    });
    await _settle();
    expect(sdk.inAppIncomingCall.value, isNull);
  });
}
