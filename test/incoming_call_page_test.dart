import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _FakePlatform extends IsometrikFlutterCallPlatform
    with MockPlatformInterfaceMixin {}

void main() {
  final sdk = IsometrikCallSdk.instance;

  setUp(() => IsometrikFlutterCallPlatform.instance = _FakePlatform());
  tearDown(() => sdk.inAppIncomingCall.value = null);

  Future<void> pump(
    WidgetTester tester,
    IsometrikIncomingCall call, {
    IsometrikCallStrings? strings,
  }) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    sdk.inAppIncomingCall.value = call;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => IsometrikIncomingCallPage.show(
                  context,
                  sdk: sdk,
                  call: call,
                  appName: 'Acme',
                  strings: strings,
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('1:1 voice call: app line, caller, accept / decline', (
    tester,
  ) async {
    await pump(
      tester,
      const IsometrikIncomingCall(
        meetingId: 'in-1',
        callerName: 'Ana Lopez',
        hasVideo: false,
      ),
    );
    expect(find.text('Acme · Voice call'), findsOneWidget);
    expect(find.text('Ana Lopez'), findsOneWidget);
    expect(find.bySemanticsLabel('Accept'), findsOneWidget);
    expect(find.bySemanticsLabel('Decline'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('group video call shows who is calling, localized', (
    tester,
  ) async {
    await pump(
      tester,
      const IsometrikIncomingCall(
        meetingId: 'in-2',
        callerName: 'Design team',
        hasVideo: true,
        isGroupCall: true,
        initiatorName: 'Bob',
      ),
      strings: const IsometrikCallStrings(
        videoCall: 'Appel vidéo',
        accept: 'Répondre',
        decline: 'Refuser',
      ),
    );
    expect(find.text('Acme · Appel vidéo'), findsOneWidget);
    expect(find.text('Design team'), findsOneWidget);
    expect(find.text('Bob'), findsOneWidget);
    expect(find.bySemanticsLabel('Répondre'), findsOneWidget);
  });

  testWidgets('closes when the call stops ringing', (tester) async {
    await pump(
      tester,
      const IsometrikIncomingCall(
        meetingId: 'in-3',
        callerName: 'Cara',
        hasVideo: false,
      ),
    );
    expect(find.text('Cara'), findsOneWidget);
    sdk.inAppIncomingCall.value = null;
    await tester.pumpAndSettle();
    expect(find.text('Cara'), findsNothing);
    expect(find.text('open'), findsOneWidget);
  });
}
