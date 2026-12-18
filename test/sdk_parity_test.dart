import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';
import 'package:isometrik_flutter_call/src/api/isometrik_endpoints.dart';
import 'package:isometrik_flutter_call/src/api/isometrik_http_client.dart';

/// Behaviour kept in step with the web SDK (see SDK_PARITY.md).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const endpoint = IsometrikEndpoint(
    path: '/meetings/v1/meetings',
    method: IsometrikHttpMethod.get,
  );

  IsometrikHttpClient client(
    http.Response Function(http.Request req) reply, {
    void Function(IsometrikApiError e)? onUnauthorized,
  }) => IsometrikHttpClient(
    baseUrl: 'https://api.example.test',
    meetingHeaders: () => <String, String>{'userToken': 't'},
    authHeaders: () => <String, String>{'userSecret': 's'},
    httpClient: MockClient((req) async => reply(req)),
    onUnauthorized: onUnauthorized,
  );

  Map<String, dynamic> id(Map<String, dynamic> json) => json;

  group('401 handling', () {
    test('a 401 on a user-token request calls onUnauthorized', () async {
      final seen = <IsometrikApiError>[];
      final c = client(
        (_) => http.Response('{"msg":"token expired"}', 401),
        onUnauthorized: seen.add,
      );
      final r = await c.sendJson(endpoint, decode: id);
      expect(r, isA<IsometrikFailure<Map<String, dynamic>>>());
      expect(seen, hasLength(1));
      expect((seen.single as IsometrikServerMessageError).statusCode, 401);
    });

    test('a 401 on an auth request (login) does not', () async {
      final seen = <IsometrikApiError>[];
      final c = client(
        (_) => http.Response('{"error":"Wrong password"}', 401),
        onUnauthorized: seen.add,
      );
      await c.sendJson(endpoint, decode: id, useMeetingHeaders: false);
      expect(seen, isEmpty);
    });

    test('sessionExpired fires once per session', () async {
      final sdk = IsometrikCallSdk.instance;
      await sdk.updateUserSession(userId: 'u1', userToken: 'tok');
      final events = <IsometrikApiError>[];
      final sub = sdk.sessionExpired.listen(events.add);

      sdk.debugReportUnauthorized(const IsometrikHttpError(401));
      sdk.debugReportUnauthorized(const IsometrikHttpError(401));
      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(1));

      await sdk.updateUserSession(userId: 'u1', userToken: 'new-tok');
      sdk.debugReportUnauthorized(const IsometrikHttpError(401));
      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(2));
      await sub.cancel();
    });
  });

  group('error bodies', () {
    test('a 4xx body with only msg keeps its text and status', () async {
      final c = client(
        (_) => http.Response('{"msg":"No meetings found."}', 404),
      );
      final r = await c.sendJson(endpoint, decode: id);
      final error = (r as IsometrikFailure).error;
      expect(error, isA<IsometrikServerMessageError>());
      expect((error as IsometrikServerMessageError).statusCode, 404);
      expect(error.message, 'No meetings found.');
    });

    test('a 5xx body with only msg stays a retryable HTTP error', () async {
      final c = client((_) => http.Response('{"msg":"busy"}', 503));
      final r = await c.sendJson(endpoint, decode: id);
      final error = (r as IsometrikFailure).error;
      expect(error, isA<IsometrikHttpError>());
      expect((error as IsometrikHttpError).statusCode, 503);
    });
  });

  test('getMeetings: 404 "No meetings found." is an empty list', () async {
    for (final body in <String>[
      '{"error":"No meetings found."}',
      '{"msg":"No meetings found."}',
    ]) {
      final repo = IsometrikMeetingRepository(
        client((_) => http.Response(body, 404)),
      );
      final r = await repo.getMeetings();
      expect(r, isA<IsometrikSuccess<List<IsometrikMeeting>>>());
      expect((r as IsometrikSuccess<List<IsometrikMeeting>>).data, isEmpty);
    }
  });

  test('getMeetings: other 404s are still failures', () async {
    final repo = IsometrikMeetingRepository(
      client((_) => http.Response('{"error":"Endpoint not found"}', 404)),
    );
    expect(await repo.getMeetings(), isA<IsometrikFailure>());
  });

  group('tolerant parsing', () {
    test('ack accepts stringly typed fields', () {
      final ack = IsometrikMeetingAck.fromJson(<String, dynamic>{
        'membersCount': '3',
        'error': 42,
      });
      expect(ack.membersCount, 3);
      expect(ack.error, '42');
    });

    test('member accepts string booleans', () {
      final m = IsometrikCallMember.fromJson(<String, dynamic>{
        'memberId': 7,
        'isPublishing': 'true',
        'isAdmin': 0,
      });
      expect(m.memberId, '7');
      expect(m.isPublishing, isTrue);
      expect(m.isAdmin, isFalse);
    });

    test('directory user unwraps {user: ...} and {data: ...}', () {
      for (final key in <String>['user', 'data']) {
        final u = IsometrikDirectoryUser.fromJson(<String, dynamic>{
          key: <String, dynamic>{
            'userId': 'u1',
            'userName': 'Joe',
            'createdAt': '1700',
          },
        });
        expect(u.userId, 'u1');
        expect(u.userName, 'Joe');
        expect(u.createdAt, 1700);
      }
    });

    test('meeting unwraps {meeting: ...}, keeping the outer action', () {
      final m = IsometrikMeeting.fromJson(<String, dynamic>{
        'action': 'meetingCreated',
        'meeting': <String, dynamic>{
          'meetingId': 'm1',
          'rtcToken': 'rtc',
          'customType': 'VideoCall',
        },
      });
      expect(m.meetingId, 'm1');
      expect(m.rtcToken, 'rtc');
      expect(m.callType, IsometrikLiveCallType.videoCall);
      expect(m.meetingAction, IsometrikMeetingAction.meetingCreated);
    });

    test('a data object next to a top-level meeting id is not unwrapped', () {
      final m = IsometrikMeeting.fromJson(<String, dynamic>{
        'meetingId': 'm1',
        'data': <String, dynamic>{'meetingId': 'other'},
      });
      expect(m.meetingId, 'm1');
    });
  });
}
