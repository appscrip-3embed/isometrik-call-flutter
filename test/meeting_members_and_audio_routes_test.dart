import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';

void main() {
  group('IsometrikMeetingMembersList', () {
    test('parses the members API response', () {
      final list = IsometrikMeetingMembersList.fromJson(<String, dynamic>{
        'msg': 'Meeting members fetched successfully.',
        'membersCount': 2,
        'meetingMembers': <Map<String, dynamic>>[
          <String, dynamic>{
            'userProfileImageUrl':
                'https://res.cloudinary.com/demo/image/upload/sample.jpg',
            'userName': 'koko',
            'userIdentifier': 'jojo2@lolo.com',
            'userId': '5fb4feb921a38e7b81fac663',
            'online': false,
            'metaData': <String, dynamic>{'country': 'India'},
            'leaveTime': 1556738887226,
            'lastSeen': -1,
            'joinTime': 1563538887226,
            'isPublishing': true,
            'isHost': true,
            'isAdmin': true,
            'deviceId': 'Xc45ft',
            'accepted': true,
          },
        ],
      });

      expect(list.membersCount, 2);
      expect(list.members, hasLength(1));
      final m = list.members.single;
      expect(m.userId, '5fb4feb921a38e7b81fac663');
      expect(m.userName, 'koko');
      expect(m.isPublishing, isTrue);
      expect(m.accepted, isTrue);
      expect(m.deviceId, 'Xc45ft');
      expect(m.metaData['country'], 'India');
      // leaveTime is before joinTime → still in the call.
      expect(m.hasLeft, isFalse);
    });

    test('hasLeft when leaveTime is after joinTime', () {
      final m = IsometrikMeetingMemberDetail.fromJson(<String, dynamic>{
        'userId': 'u1',
        'joinTime': 100,
        'leaveTime': 200,
      });
      expect(m.hasLeft, isTrue);
    });

    test('tolerates a missing list', () {
      final list = IsometrikMeetingMembersList.fromJson(<String, dynamic>{});
      expect(list.members, isEmpty);
      expect(list.membersCount, 0);
    });
  });

  test('IsometrikEligibleMembersList parses the eligible API response', () {
    final list = IsometrikEligibleMembersList.fromJson(<String, dynamic>{
      'msg': 'Eligible members for adding to meeting fetched successfully.',
      'meetingEligibleMembers': <Map<String, dynamic>>[
        <String, dynamic>{
          'userProfileImageUrl': 'https://example.com/a.jpg',
          'userName': 'koko',
          'userIdentifier': 'jojo2@lolo.com',
          'userId': '5fb4feb921a38e7b81fac663',
          'online': false,
          'metaData': <String, dynamic>{'country': 'India'},
          'lastSeen': -1,
        },
      ],
    });
    expect(list.members.single.userId, '5fb4feb921a38e7b81fac663');
    expect(list.members.single.lastSeen, -1);
  });

  test('IsometrikAddMeetingMembersRequest body', () {
    const req = IsometrikAddMeetingMembersRequest(
      meetingId: 'm1',
      members: <String>['a', 'b'],
    );
    expect(req.toJson(), <String, dynamic>{
      'members': <String>['a', 'b'],
      'meetingId': 'm1',
    });
  });

  group('IsometrikAudioRoute', () {
    test('parses native route maps', () {
      final routes = IsometrikAudioRoute.listFrom(<Object?>[
        <Object?, Object?>{
          'id': 'receiver',
          'name': 'iPhone',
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
          'id': 'BT-UID',
          'name': "Rasika's AirPods",
          'type': 'bluetooth',
          'selected': true,
        },
        'garbage',
      ]);
      expect(routes, hasLength(3));
      expect(routes.where((r) => r.isExternal).single.name, "Rasika's AirPods");
      expect(routes.singleWhere((r) => r.isSelected).id, 'BT-UID');
      expect(routes.first.isExternal, isFalse);
    });

    test('unknown type and missing id fall back safely', () {
      final r = IsometrikAudioRoute.fromMap(<Object?, Object?>{'type': 'x'});
      expect(r.type, IsometrikAudioRouteType.unknown);
      expect(r.id, 'unknown');
      expect(r.isSelected, isFalse);
    });

    test('value equality (drives change detection)', () {
      const a = IsometrikAudioRoute(
        id: 'speaker',
        name: 'Speaker',
        type: IsometrikAudioRouteType.speaker,
      );
      const b = IsometrikAudioRoute(
        id: 'speaker',
        name: 'Speaker',
        type: IsometrikAudioRouteType.speaker,
      );
      expect(a, b);
      expect(a.hashCode, b.hashCode);
    });
  });
}
