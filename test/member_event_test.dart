import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';
import 'package:isometrik_flutter_call/src/utils/member_event.dart';

IsometrikMeeting _m(Map<String, dynamic> json) =>
    IsometrikMeeting.fromJson(<String, dynamic>{'meetingId': 'm1', ...json});

void main() {
  group('isLocalMemberEvent', () {
    test('decline: only userId / senderId name the decliner', () {
      // The caller (me) is createdBy; the callee declined.
      final callerSees = _m(<String, dynamic>{
        'action': 'joinRequestReject',
        'createdBy': 'me',
        'initiatorIdentifier': 'me',
      });
      expect(isLocalMemberEvent(callerSees, 'me'), isFalse);
      expect(
        isLocalMemberEvent(
          _m(<String, dynamic>{'action': 'joinRequestReject', 'userId': 'me'}),
          'me',
        ),
        isTrue,
      );
      expect(
        isLocalMemberEvent(
          _m(<String, dynamic>{
            'action': 'joinRequestReject',
            'senderId': 'me',
            'createdBy': 'peer',
          }),
          'me',
        ),
        isTrue,
      );
    });

    test('leave keeps the older fallbacks', () {
      expect(
        isLocalMemberEvent(
          _m(<String, dynamic>{'action': 'memberLeave', 'createdBy': 'me'}),
          'me',
        ),
        isTrue,
      );
      expect(
        isLocalMemberEvent(
          _m(<String, dynamic>{
            'action': 'memberLeave',
            'userId': 'peer',
            'createdBy': 'me',
          }),
          'me',
        ),
        isFalse,
      );
    });

    test('no signed-in user: never local', () {
      final m = _m(<String, dynamic>{'action': 'memberLeave', 'userId': 'me'});
      expect(isLocalMemberEvent(m, null), isFalse);
      expect(isLocalMemberEvent(m, ''), isFalse);
    });
  });
}
