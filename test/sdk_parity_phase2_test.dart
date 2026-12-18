import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call_platform_interface.dart';
import 'package:isometrik_flutter_call/src/api/isometrik_http_client.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

/// Phase 2 of the web parity work (see SDK_PARITY.md): v2 public meetings,
/// stop publishing / keep membership, connectCall, create user + upload.
class _FakePlatform extends IsometrikFlutterCallPlatform
    with MockPlatformInterfaceMixin {
  final StreamController<Map<String, dynamic>> nativeEvents =
      StreamController<Map<String, dynamic>>.broadcast();

  @override
  Stream<Map<String, dynamic>> events() => nativeEvents.stream;

  @override
  Future<bool> canMakeOutgoingCall() async => true;

  @override
  Future<void> startOutgoingCall({
    required String calleeName,
    required String callId,
    bool hasVideo = false,
    Map<String, dynamic>? metadata,
  }) async {}

  @override
  Future<void> scheduleHangup({required double seconds}) async {}

  @override
  Future<void> cancelScheduledHangup() async {}

  @override
  Future<void> endCurrentCall({
    String? callId,
    String reason = 'local',
  }) async {}
}

/// Fake REST server: records `METHOD path?query body` and answers with [reply].
class _Server {
  final List<String> requests = <String>[];
  final List<http.Request> raw = <http.Request>[];
  http.Response Function(http.Request req) reply = (_) =>
      http.Response('{}', 200);

  IsometrikHttpClient client() => IsometrikHttpClient(
    baseUrl: 'https://api.example.test',
    meetingHeaders: () => <String, String>{'userToken': 't'},
    authHeaders: () => <String, String>{'userSecret': 's'},
    httpClient: MockClient((req) async {
      raw.add(req);
      final q = req.url.query;
      requests.add('${req.method} ${req.url.path}${q.isEmpty ? '' : '?$q'}');
      return reply(req);
    }),
  );

  List<String> matching(String part) =>
      requests.where((r) => r.contains(part)).toList();
}

Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final sdk = IsometrikCallSdk.instance;
  final platform = _FakePlatform();
  late _Server server;

  setUpAll(() {
    IsometrikFlutterCallPlatform.instance = platform;
    sdk.attachMeetingRouterToMqtt();
    IsometrikCallController.preconnectWhileRinging = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('flutter.baseflow.com/permissions/methods'),
          (call) async {
            final asked = (call.arguments as List<Object?>?) ?? <Object?>[];
            return switch (call.method) {
              'requestPermissions' => <int, int>{
                for (final p in asked) p! as int: 1,
              },
              _ => 1,
            };
          },
        );
  });

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    server = _Server();
    sdk.debugHttpClient = server.client();
    sdk.session.configuration = IsometrikCallConfiguration(
      accountId: 'acc',
      projectId: 'proj',
      keysetId: 'keyset',
      licenseKey: 'license',
      appSecret: 'app',
      userSecret: 'user',
    );
    sdk.session.deviceId = 'dev-1';
    sdk.session.updateSession(userId: 'me', userToken: 'tok');
    sdk.terminalActionRetryDelay = Duration.zero;
    sdk.meetingRouterContext
      ..currentUserId = 'me'
      ..callDetailsMeetingId = null
      ..uiMeetingId = null
      ..nativeCallActive = false
      ..outgoingCallPending = false
      ..callAnsweredByDeviceId = null;
  });

  tearDown(() => debugDefaultTargetPlatformOverride = null);

  /// Joins [mid] on v2 so the SDK knows it as a public meeting.
  Future<void> joinPublic(String mid) async {
    server.reply = (req) => req.url.path.endsWith('/v2/publish/start')
        ? http.Response(
            jsonEncode(<String, dynamic>{'meetingId': mid, 'rtcToken': 'rtc'}),
            200,
          )
        : http.Response('{}', 200);
    final r = await sdk.joinMeeting(meetingId: mid, publicMeeting: true);
    expect(r, isA<IsometrikSuccess<IsometrikMeeting>>());
    server.requests.clear();
    server.reply = (_) => http.Response('{}', 200);
  }

  group('repository v2 routes', () {
    test('use the web SDK paths and bodies', () async {
      final repo = IsometrikMeetingRepository(server.client());
      server.reply = (_) =>
          http.Response('{"meetingId":"g-1","rtcToken":"rtc"}', 200);
      await repo.createPublicMeeting(
        body: IsometrikCreateMeetingRequest(
          members: const <String>['a', 'b'],
          deviceId: 'dev-1',
          customType: 'GroupCall',
          audioOnly: false,
        ),
      );
      await repo.joinPublicMeeting(meetingId: 'g-1');
      await repo.startPublicPublishing(meetingId: 'g-1', deviceId: 'dev-1');
      await repo.stopPublishing(meetingId: 'g-1');
      await repo.stopPublicPublishing(meetingId: 'g-1');
      await repo.leavePublicMeeting(meetingId: 'g-1');

      expect(server.requests, <String>[
        'POST /meetings/v2/meeting',
        'POST /meetings/v2/join',
        'POST /meetings/v2/publish/start',
        'POST /meetings/v1/publish/stop',
        'POST /meetings/v2/publish/stop',
        'DELETE /meetings/v2/leave?meetingId=g-1',
      ]);
      expect(jsonDecode(server.raw[1].body), <String, dynamic>{
        'meetingId': 'g-1',
      });
      expect(jsonDecode(server.raw[2].body), <String, dynamic>{
        'meetingId': 'g-1',
        'deviceId': 'dev-1',
      });
    });
  });

  group('public meetings', () {
    test('joining on v2 tolerates "already a member" and fills from the '
        'meetings list', () async {
      server.reply = (req) {
        final path = req.url.path;
        if (path.endsWith('/v2/join')) {
          return http.Response('{"error":"Already a member"}', 400);
        }
        if (path.endsWith('/meetings/v1/meetings')) {
          return http.Response(
            jsonEncode(<String, dynamic>{
              'meetings': <Map<String, dynamic>>[
                <String, dynamic>{
                  'meetingId': 'pub-1',
                  'meetingDescription': 'Standup',
                  'customType': 'GroupCall',
                },
              ],
            }),
            200,
          );
        }
        if (path.endsWith('/v2/publish/start')) {
          return http.Response('{"rtcToken":"rtc"}', 200);
        }
        return http.Response('{}', 200);
      };

      final r = await sdk.joinMeeting(meetingId: 'pub-1', publicMeeting: true);

      final meeting = (r as IsometrikSuccess<IsometrikMeeting>).data;
      expect(meeting.meetingId, 'pub-1');
      expect(meeting.rtcToken, 'rtc');
      expect(meeting.groupTitle, 'Standup');
      expect(server.matching('/accept'), isEmpty);
      expect(sdk.isPublicMeeting('pub-1'), isTrue);
    });

    test('a v2 join failure other than 400 stops there', () async {
      server.reply = (_) => http.Response('{"error":"Not found"}', 404);
      final r = await sdk.joinMeeting(meetingId: 'pub-x', publicMeeting: true);
      expect(r, isA<IsometrikFailure<IsometrikMeeting>>());
      expect(server.matching('/publish/start'), isEmpty);
      expect(sdk.isPublicMeeting('pub-x'), isFalse);
    });

    test('leave, stop and start publishing use the v2 routes', () async {
      await joinPublic('pub-2');

      await sdk.startPublishing(meetingId: 'pub-2');
      await sdk.stopPublishing(meetingId: 'pub-2');
      await sdk.leaveMeetingOnce('pub-2');

      expect(server.requests, <String>[
        'POST /meetings/v2/publish/start',
        'POST /meetings/v2/publish/stop',
        'DELETE /meetings/v2/leave?meetingId=pub-2',
      ]);
      expect(sdk.isPublicMeeting('pub-2'), isFalse);
    });

    test('v1 meetings keep the v1 routes', () async {
      await sdk.stopPublishing(meetingId: 'v1-1');
      await sdk.leaveMeetingOnce('v1-1');
      expect(server.requests, <String>[
        'POST /meetings/v1/publish/stop',
        'DELETE /meetings/v1/leave?meetingId=v1-1',
      ]);
    });

    test(
      'signals go over LiveKit data once the room is up, REST before',
      () async {
        await joinPublic('pub-3');

        await sdk.publishVideoUpgradeRequest(meetingId: 'pub-3');
        expect(server.matching('/publish/message'), hasLength(1));

        final sent = <Map<String, dynamic>>[];
        sdk.attachPublicSignalChannel('pub-3', (payload) async {
          sent.add(jsonDecode(utf8.decode(payload)) as Map<String, dynamic>);
        });
        await sdk.publishVideoUpgradeRequest(meetingId: 'pub-3');

        expect(server.matching('/publish/message'), hasLength(1));
        expect(sent, <Map<String, dynamic>>[
          <String, dynamic>{
            'meetingId': 'pub-3',
            'body': 'requestToSwitchToVideoCall',
            'senderId': 'me',
          },
        ]);
        sdk.detachPublicSignalChannel('pub-3');
        await sdk.leaveMeetingOnce('pub-3');
      },
    );

    test('received data signals are routed for public meetings and the '
        'current call only', () async {
      final events = <IsometrikRoutedMeetingEvent>[];
      final sub = sdk.meetingRouter.events.listen(events.add);
      List<int> signal(String mid, {String sender = 'web-user'}) => utf8.encode(
        jsonEncode(<String, String>{
          'meetingId': mid,
          'body': 'requestToSwitchToVideoCall',
          'senderId': sender,
        }),
      );

      sdk.handlePublicSignal(signal('stranger'));
      sdk.meetingRouterContext.callDetailsMeetingId = 'cur-1';
      sdk.handlePublicSignal(signal('cur-1'));
      sdk.handlePublicSignal(signal('cur-1', sender: 'me'));
      sdk.handlePublicSignal(utf8.encode('not json'));
      await _settle();

      final upgrades = events.whereType<IsometrikRoutedVideoUpgradeRequest>();
      expect(upgrades.map((e) => e.meeting.meetingId), <String?>['cur-1']);
      await sub.cancel();
    });
  });

  group('controller', () {
    test(
      'endCall(keepMembership: true) stops publishing instead of leaving',
      () async {
        final c = IsometrikCallController(
          sdk: sdk,
          meetingId: 'sched-1',
          peerName: 'Ana',
          isOutgoing: true,
        );
        c.debugMarkConnected();
        await c.endCall(keepMembership: true);
        await _settle();

        expect(server.matching('/publish/stop'), <String>[
          'POST /meetings/v1/publish/stop',
        ]);
        expect(server.matching('/leave'), isEmpty);
        expect(sdk.isMeetingTerminated('sched-1'), isFalse);
        c.dispose();
      },
    );

    test('connectCall starts connecting at once and needs a token', () async {
      expect(
        sdk.connectCall(
          IsometrikMeeting.fromJson(<String, dynamic>{'meetingId': 'host-1'}),
        ),
        isNull,
      );

      final c = sdk.connectCall(
        IsometrikMeeting.fromJson(<String, dynamic>{
          'meetingId': 'host-1',
          'rtcToken': 'rtc',
          'customType': 'VideoCall',
        }),
        peerName: 'Dr. Lee',
        publishingAlreadyStarted: true,
        triggerPermissionsOnCallIntent: false,
      )!;
      expect(c.peerName, 'Dr. Lee');
      expect(c.hasVideo, isTrue);
      expect(c.publishingAlreadyStarted, isTrue);
      expect(sdk.meetingRouterContext.callDetailsMeetingId, 'host-1');
      await _settle();
      // Publishing was authorized by the host backend: no publish/start.
      expect(server.matching('/publish/start'), isEmpty);
      await c.endCall();
      c.dispose();
    });
  });

  group('users', () {
    test('createUser posts the web SDK body with app credentials', () async {
      server.reply = (_) => http.Response(
        '{"userId":"u-9","userName":"Ana","userIdentifier":"ana@x.io"}',
        200,
      );
      final r = await sdk.createUser(
        const IsometrikCreateUserRequest(
          userName: 'Ana',
          userIdentifier: 'ana@x.io',
          password: 'pw',
          userProfileImageUrl: 'https://cdn/x.png',
        ),
      );

      expect(
        (r as IsometrikSuccess<IsometrikDirectoryUser>).data.userId,
        'u-9',
      );
      expect(server.requests.single, 'POST /chat/user');
      expect(server.raw.single.headers['userSecret'], 's');
      expect(jsonDecode(server.raw.single.body), <String, dynamic>{
        'userName': 'Ana',
        'userIdentifier': 'ana@x.io',
        'password': 'pw',
        'metaData': <String, dynamic>{},
        'messageNotificationEmail': 'ana@x.io',
        'emailNotifications': true,
        'clubEmailNotifications': true,
        'userProfileImageUrl': 'https://cdn/x.png',
      });
    });

    test(
      'uploadUserProfileImage gets a presigned URL and PUTs the bytes',
      () async {
        server.reply = (req) => req.method == 'GET'
            ? http.Response(
                '{"presignedUrl":"https://s3.example.test/up?sig=1",'
                '"mediaUrl":"https://cdn.example.test/ana.png"}',
                200,
              )
            : http.Response('', 200);

        final r = await sdk.uploadUserProfileImage(
          bytes: <int>[1, 2, 3],
          mimeType: 'image/png',
          userIdentifier: ' ana@x.io ',
        );

        expect(
          (r as IsometrikSuccess<String>).data,
          'https://cdn.example.test/ana.png',
        );
        expect(server.requests, <String>[
          'GET /chat/user/presignedurl/create'
              '?userIdentifier=ana%40x.io&mediaExtension=png',
          'PUT /up?sig=1',
        ]);
        final put = server.raw.last;
        expect(put.bodyBytes, <int>[1, 2, 3]);
        expect(put.headers['content-type'], startsWith('image/png'));
        expect(put.headers.containsKey('userToken'), isFalse);
      },
    );

    test(
      'uploadUserProfileImage refuses bad input before any request',
      () async {
        final wrongType = await sdk.uploadUserProfileImage(
          bytes: <int>[1],
          mimeType: 'image/bmp',
          userIdentifier: 'ana',
        );
        final empty = await sdk.uploadUserProfileImage(
          bytes: <int>[],
          mimeType: 'image/jpeg',
          userIdentifier: 'ana',
        );
        expect(wrongType, isA<IsometrikFailure<String>>());
        expect(empty, isA<IsometrikFailure<String>>());
        expect(server.requests, isEmpty);
      },
    );

    test('uploadUserProfileImage refuses a non-HTTPS upload URL', () async {
      server.reply = (_) => http.Response(
        '{"presignedUrl":"http://s3.example.test/up",'
        '"mediaUrl":"https://cdn.example.test/a.png"}',
        200,
      );
      final r = await sdk.uploadUserProfileImage(
        bytes: <int>[1],
        mimeType: 'image/webp',
        userIdentifier: 'ana',
      );
      expect(r, isA<IsometrikFailure<String>>());
      expect(server.requests, hasLength(1));
    });
  });
}
