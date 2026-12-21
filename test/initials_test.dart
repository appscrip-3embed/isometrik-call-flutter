import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';

void main() {
  group('isometrikInitials', () {
    test('skips honorific, uses first + last name', () {
      expect(isometrikInitials('Mr shweta kumar'), 'SK');
      expect(isometrikInitials('Mrs. Shweta Kumar'), 'SK');
      expect(isometrikInitials('Dr Raj K Mehta'), 'RM');
    });

    test('single name after honorific gives one letter', () {
      expect(isometrikInitials('Mr Shweta'), 'S');
      expect(isometrikInitials('Mr. shweta'), 'S');
      expect(isometrikInitials('shweta'), 'S');
    });

    test('honorific alone is kept', () {
      expect(isometrikInitials('Mr'), 'M');
    });

    test('blank name', () {
      expect(isometrikInitials(''), '?');
      expect(isometrikInitials('   '), '?');
    });

    test('extra whitespace', () {
      expect(isometrikInitials('  asha   rao  '), 'AR');
    });
  });

  group('IsometrikMeeting.isGroupMeeting', () {
    test('1:1 placeholder description is not a group', () {
      const m = IsometrikMeeting(
        customType: 'AudioCall',
        meetingDescription: 'NA',
      );
      expect(m.isGroupMeeting, isFalse);
      expect(m.groupTitle, isNull);
    });

    test('audio call with a group title but at most two members is 1:1', () {
      final m = IsometrikMeeting(
        customType: 'AudioCall',
        audioOnly: true,
        meetingDescription: 'Sales Team',
        members: <IsometrikCallMember>[
          IsometrikCallMember(memberId: 'a'),
          IsometrikCallMember(memberId: 'b'),
        ],
      );
      expect(m.isGroupMeeting, isFalse);
      expect(m.groupTitle, 'Sales Team');
    });

    test('titled audio call with no members yet is a group', () {
      const m = IsometrikMeeting(
        customType: 'AudioCall',
        audioOnly: true,
        meetingDescription: 'Sales Team',
      );
      expect(m.isGroupMeeting, isTrue);
      expect(m.groupTitle, 'Sales Team');
    });

    test('audio call with more than two members is a group', () {
      final m = IsometrikMeeting(
        customType: 'AudioCall',
        audioOnly: true,
        meetingDescription: 'Sales Team',
        members: <IsometrikCallMember>[
          IsometrikCallMember(memberId: 'a'),
          IsometrikCallMember(memberId: 'b'),
          IsometrikCallMember(memberId: 'c'),
        ],
      );
      expect(m.isGroupMeeting, isTrue);
    });

    test('GroupCall type is a group', () {
      const m = IsometrikMeeting(customType: 'GroupCall', audioOnly: false);
      expect(m.isGroupMeeting, isTrue);
    });
  });
}
