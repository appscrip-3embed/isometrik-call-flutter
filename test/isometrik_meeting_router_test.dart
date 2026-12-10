import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';

void main() {
  test('meetingCreated always emits MeetingCreated', () {
    final ctx = IsometrikMeetingRouterContext()..currentUserId = 'u1';
    final router = IsometrikMeetingRouter(context: ctx);
    final m = IsometrikMeeting.fromJson(<String, dynamic>{
      'action': 'meetingCreated',
      'meetingId': 'm1',
    });
    final out = router.route(m);
    expect(out, isA<List<IsometrikRoutedMeetingEvent>>());
    expect(out.single, isA<IsometrikRoutedMeetingCreated>());
  });

  test('meetingEnded matches uiMeetingId', () {
    final ctx = IsometrikMeetingRouterContext()..uiMeetingId = 'm1';
    final router = IsometrikMeetingRouter(context: ctx);
    final m = IsometrikMeeting.fromJson(<String, dynamic>{
      'action': 'meetingEndedDueToNoUserPublishing',
      'meetingId': 'm1',
    });
    expect(router.route(m).single, isA<IsometrikRoutedMeetingEnded>());
  });

  test('remote publishing started when outgoing pending and other user', () {
    final ctx = IsometrikMeetingRouterContext()
      ..currentUserId = 'u1'
      ..outgoingCallPending = true;
    final router = IsometrikMeetingRouter(context: ctx);
    final m = IsometrikMeeting.fromJson(<String, dynamic>{
      'action': 'publishingStarted',
      'meetingId': 'm1',
      'userId': 'u2',
    });
    expect(
      router.route(m).single,
      isA<IsometrikRoutedRemotePublishingStarted>(),
    );
  });

  test('messagePublished callRinging from peer', () {
    final ctx = IsometrikMeetingRouterContext()..currentUserId = 'u1';
    final router = IsometrikMeetingRouter(context: ctx);
    final m = IsometrikMeeting.fromJson(<String, dynamic>{
      'action': 'messagePublished',
      'senderId': 'u2',
      'body': 'callRinging',
    });
    expect(router.route(m).single, isA<IsometrikRoutedCallRinging>());
  });

  test('memberLeave matches uiMeetingId when callDetails unset', () {
    final ctx = IsometrikMeetingRouterContext()..uiMeetingId = 'm1';
    final router = IsometrikMeetingRouter(context: ctx);
    final m = IsometrikMeeting.fromJson(<String, dynamic>{
      'action': 'memberLeave',
      'meetingId': 'm1',
    });
    expect(router.route(m).single, isA<IsometrikRoutedMemberLeftOrRejected>());
  });

  group('video upgrade messages from the peer', () {
    IsometrikRoutedMeetingEvent route(String body, {String sender = 'u2'}) {
      final ctx = IsometrikMeetingRouterContext()..currentUserId = 'u1';
      return IsometrikMeetingRouter(context: ctx)
          .route(
            IsometrikMeeting.fromJson(<String, dynamic>{
              'action': 'messagePublished',
              'meetingId': 'm1',
              'senderId': sender,
              'body': body,
            }),
          )
          .single;
    }

    test('request / accepted / rejected / cancelled', () {
      expect(
        route('requestToSwitchToVideoCall'),
        isA<IsometrikRoutedVideoUpgradeRequest>(),
      );
      expect(
        route('requestToSwitchToVideoCallAccepted'),
        isA<IsometrikRoutedVideoUpgradeAccepted>(),
      );
      expect(
        route('requestToSwitchToVideoCallRejected'),
        isA<IsometrikRoutedVideoUpgradeRejected>(),
      );
      expect(
        route('requestToSwitchToVideoCallCancelled'),
        isA<IsometrikRoutedVideoUpgradeCancelled>(),
      );
    });

    test('cancelled keeps old exhaustive switches working', () {
      final e = route('requestToSwitchToVideoCallCancelled');
      expect(e, isA<IsometrikRoutedIgnored>());
      expect(legacyHostSwitch(e), 'ignored');
      expect((e as IsometrikRoutedIgnored).reason, contains('cancelled'));
    });

    test('own messages and unknown bodies are ignored', () {
      expect(
        route('requestToSwitchToVideoCall', sender: 'u1'),
        isA<IsometrikRoutedIgnored>(),
      );
      expect(route('somethingNew'), isA<IsometrikRoutedIgnored>());
    });
  });
}

/// Host apps written before `IsometrikRoutedVideoUpgradeCancelled` existed
/// switch exhaustively over the events; this must keep compiling and treat
/// a cancellation as ignored.
String legacyHostSwitch(IsometrikRoutedMeetingEvent e) => switch (e) {
  IsometrikRoutedMeetingCreated() => 'created',
  IsometrikRoutedMeetingEnded() => 'ended',
  IsometrikRoutedMemberLeftOrRejected() => 'left',
  IsometrikRoutedRemotePublishingStarted() => 'publishing',
  IsometrikRoutedLocalSessionSuperseded() => 'superseded',
  IsometrikRoutedCallRinging() => 'ringing',
  IsometrikRoutedVideoUpgradeRequest() => 'request',
  IsometrikRoutedVideoUpgradeRejected() => 'rejected',
  IsometrikRoutedVideoUpgradeAccepted() => 'accepted',
  IsometrikRoutedIgnored() => 'ignored',
};
