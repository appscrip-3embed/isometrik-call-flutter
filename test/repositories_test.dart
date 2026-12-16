import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';
import 'package:isometrik_flutter_call/src/api/isometrik_http_client.dart';

/// Captures each request and answers with [reply].
class _Server {
  _Server(this.reply);

  final String Function(http.Request req) reply;
  final List<http.Request> requests = <http.Request>[];

  IsometrikHttpClient client() => IsometrikHttpClient(
    baseUrl: 'https://api.example.test',
    meetingHeaders: () => <String, String>{'userToken': 't'},
    authHeaders: () => <String, String>{'userSecret': 's'},
    httpClient: MockClient((req) async {
      requests.add(req);
      return http.Response(reply(req), 200);
    }),
  );

  http.Request get last => requests.last;
  Map<String, dynamic> get lastBody =>
      jsonDecode(last.body) as Map<String, dynamic>;
}

void main() {
  group('IsometrikMeetingRepository', () {
    late _Server server;
    late IsometrikMeetingRepository repo;

    setUp(() {
      server = _Server((req) {
        if (req.url.path == '/meetings/v1/meetings') {
          return '{"meetings":[{"meetingId":"m1"},{"meetingId":"m2"}]}';
        }
        if (req.url.path == '/meetings/v1/members' && req.method == 'GET') {
          return '{"members":[]}';
        }
        if (req.url.path == '/meetings/v1/eligible/members') {
          return '{"meetingMembers":[]}';
        }
        return '{"meetingId":"m1","rtcToken":"rtc"}';
      });
      repo = IsometrikMeetingRepository(server.client());
    });

    test('getMeetings', () async {
      final r = await repo.getMeetings();
      expect(server.last.method, 'GET');
      expect(
        (r as IsometrikSuccess<List<IsometrikMeeting>>).data.map(
          (m) => m.meetingId,
        ),
        <String>['m1', 'm2'],
      );
    });

    test('createMeeting sends the request body', () async {
      final r = await repo.createMeeting(
        body: IsometrikCreateMeetingRequest.forCallee(
          memberId: 'u2',
          deviceId: 'd1',
          callType: IsometrikLiveCallType.audioCall,
        ),
      );
      expect(server.last.method, 'POST');
      expect(server.last.url.path, '/meetings/v1/meeting');
      expect(server.lastBody['members'], <String>['u2']);
      expect(server.lastBody['audioOnly'], isTrue);
      expect(server.lastBody['customType'], 'AudioCall');
      expect((r as IsometrikSuccess<IsometrikMeeting>).data.meetingId, 'm1');
    });

    test('accept / reject / start publishing', () async {
      await repo.acceptCall(meetingId: 'm1', deviceId: 'd1');
      expect(server.last.url.path, '/meetings/v1/accept');
      expect(server.lastBody, <String, dynamic>{
        'meetingId': 'm1',
        'deviceId': 'd1',
      });
      await repo.rejectCall(meetingId: 'm1', deviceId: 'd1');
      expect(server.last.url.path, '/meetings/v1/reject');
      await repo.startPublishing(meetingId: 'm1', deviceId: 'd1');
      expect(server.last.url.path, '/meetings/v1/publish/start');
    });

    test('leaveMeeting is a DELETE with the meeting id in the query', () async {
      final r = await repo.leaveMeeting(meetingId: 'm1');
      expect(server.last.method, 'DELETE');
      expect(server.last.url.queryParameters['meetingId'], 'm1');
      expect(r, isA<IsometrikSuccess<Null>>());
    });

    test('members, eligible members and adding people', () async {
      await repo.getMeetingMembers(meetingId: 'm1');
      expect(server.last.url.queryParameters['meetingId'], 'm1');
      await repo.getEligibleMembers(
        meetingId: 'm1',
        searchTag: ' an ',
        limit: 5,
      );
      expect(server.last.url.queryParameters, <String, String>{
        'meetingId': 'm1',
        'skip': '0',
        'limit': '5',
        'searchTag': 'an',
      });
      await repo.addMeetingMembers(meetingId: 'm1', memberIds: <String>['u3']);
      expect(server.last.method, 'PUT');
      expect(server.lastBody['members'], <String>['u3']);
    });

    test('publishMessage and push token update', () async {
      await repo.publishMessage(
        meetingId: 'm1',
        deviceId: 'd1',
        messageBody: IsometrikPublishMessage.callRinging.rawValue,
      );
      expect(server.last.url.path, '/meetings/v1/publish/message');
      expect(server.lastBody['body'], 'callRinging');
      await repo.updatePushRegistryApnsToken(
        addApnsDeviceToken: true,
        apnsDeviceToken: 'apns',
      );
      expect(server.last.method, 'PATCH');
      expect(server.last.url.path, '/chat/user');
    });
  });

  group('IsometrikAuthRepository', () {
    test('authenticate uses auth headers', () async {
      final server = _Server(
        (_) => '{"userToken":"tok","userId":"u1","msg":"ok"}',
      );
      final repo = IsometrikAuthRepository(server.client());
      final r = await repo.authenticate(email: 'a@b.c', password: 'pw');
      expect(server.last.headers['userSecret'], 's');
      expect(server.last.headers.containsKey('userToken'), isFalse);
      expect(server.lastBody['userIdentifier'], 'a@b.c');
      final session = (r as IsometrikSuccess<IsometrikAuthSession>).data;
      expect(session.userId, 'u1');
      expect(session.userToken, 'tok');
    });

    test('fetchUsers decodes the directory', () async {
      final server = _Server(
        (_) => '{"users":[{"userId":"u2","userName":"Ana"}],"msg":""}',
      );
      final repo = IsometrikAuthRepository(server.client());
      final r = await repo.fetchUsers(searchTag: 'an');
      final users = (r as IsometrikSuccess<List<IsometrikDirectoryUser>>).data;
      expect(users.single.userName, 'Ana');
      expect(server.last.url.queryParameters['searchTag'], 'an');
    });
  });

  test('blank meeting image falls back to the default', () {
    final req = IsometrikCreateMeetingRequest(
      members: const <String>['u2'],
      deviceId: 'd1',
      customType: 'GroupCall',
      audioOnly: false,
      meetingImageUrl: '  ',
      conversationId: 'c1',
    );
    expect(
      req.meetingImageUrl,
      IsometrikCreateMeetingRequest.defaultMeetingImageUrl,
    );
    expect(req.toJson()['conversationId'], 'c1');
  });
}
