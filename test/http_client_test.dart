import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';
import 'package:isometrik_flutter_call/src/api/isometrik_endpoints.dart';
import 'package:isometrik_flutter_call/src/api/isometrik_http_client.dart';

const _endpoint = IsometrikEndpoint(
  path: '/meetings/v1/meeting',
  method: IsometrikHttpMethod.post,
);

IsometrikHttpClient _client(
  MockClientHandler handler, {
  List<String>? log,
  Duration timeout = const Duration(seconds: 5),
}) => IsometrikHttpClient(
  baseUrl: 'https://api.example.test/',
  meetingHeaders: () => <String, String>{
    'appSecret': 'app-secret-value',
    'userToken': 'user-token-value',
  },
  authHeaders: () => <String, String>{'userSecret': 'user-secret-value'},
  httpClient: MockClient(handler),
  debugLog: log?.add,
  timeout: timeout,
);

Map<String, dynamic> _id(Map<String, dynamic> json) => json;

void main() {
  test('2xx JSON decodes; meeting headers and body are sent', () async {
    late http.Request seen;
    final client = _client((req) async {
      seen = req;
      return http.Response('{"meetingId":"m1"}', 200);
    });
    final r = await client.sendJson(
      _endpoint,
      body: <String, dynamic>{'a': 1},
      decode: _id,
    );
    expect(r, isA<IsometrikSuccess<Map<String, dynamic>>>());
    expect((r as IsometrikSuccess).data['meetingId'], 'm1');
    expect(seen.url.toString(), 'https://api.example.test/meetings/v1/meeting');
    expect(seen.method, 'POST');
    expect(seen.headers['appSecret'], 'app-secret-value');
    expect(seen.headers.containsKey('userSecret'), isFalse);
    expect(jsonDecode(seen.body), <String, dynamic>{'a': 1});
  });

  test('auth endpoints use auth headers', () async {
    late http.Request seen;
    final client = _client((req) async {
      seen = req;
      return http.Response('{}', 200);
    });
    await client.sendJson(_endpoint, decode: _id, useMeetingHeaders: false);
    expect(seen.headers['userSecret'], 'user-secret-value');
    expect(seen.headers.containsKey('appSecret'), isFalse);
  });

  test('empty 2xx body decodes as an empty object', () async {
    final client = _client((_) async => http.Response('', 204));
    final r = await client.sendJson(_endpoint, decode: _id);
    expect((r as IsometrikSuccess).data, isEmpty);
  });

  test('server error body becomes IsometrikServerMessageError', () async {
    final client = _client(
      (_) async =>
          http.Response('{"error":"User not found.","errorCode":1}', 404),
    );
    final r = await client.sendJson(_endpoint, decode: _id);
    final error = (r as IsometrikFailure).error;
    expect(error, isA<IsometrikServerMessageError>());
    expect(error.toString(), contains('User not found.'));
  });

  test('non-JSON error body becomes IsometrikHttpError', () async {
    final client = _client((_) async => http.Response('<html>', 502));
    final r = await client.sendJson(_endpoint, decode: _id);
    final error = (r as IsometrikFailure).error;
    expect(error, isA<IsometrikHttpError>());
    expect((error as IsometrikHttpError).statusCode, 502);
  });

  test('malformed 2xx body becomes IsometrikDecodingError', () async {
    final client = _client((_) async => http.Response('not json', 200));
    final r = await client.sendJson(_endpoint, decode: _id);
    expect((r as IsometrikFailure).error, isA<IsometrikDecodingError>());
  });

  test('transport failure becomes IsometrikNetworkError', () async {
    final client = _client((_) async => throw http.ClientException('offline'));
    final r = await client.sendJson(_endpoint, decode: _id);
    expect((r as IsometrikFailure).error, isA<IsometrikNetworkError>());
  });

  test('hung request times out', () async {
    final client = _client(
      (_) => Completer<http.Response>().future,
      timeout: const Duration(milliseconds: 20),
    );
    final r = await client.sendJson(_endpoint, decode: _id);
    final error = (r as IsometrikFailure).error;
    expect(error, isA<IsometrikNetworkError>());
    expect(error.toString(), contains('timed out'));
  });

  test('timed-out request that later succeeds reports it', () async {
    final slow = Completer<http.Response>();
    final late = Completer<Map<String, dynamic>>();
    final client = _client(
      (_) => slow.future,
      timeout: const Duration(milliseconds: 20),
    );
    final r = await client.sendJson(
      _endpoint,
      decode: _id,
      onLateSuccess: late.complete,
    );
    expect(r, isA<IsometrikFailure<Map<String, dynamic>>>());
    slow.complete(http.Response('{"meetingId":"late-1"}', 200));
    expect(await late.future, <String, dynamic>{'meetingId': 'late-1'});
  });

  test('a late failure is not reported as success', () async {
    final slow = Completer<http.Response>();
    var called = false;
    final client = _client(
      (_) => slow.future,
      timeout: const Duration(milliseconds: 20),
    );
    await client.sendJson(
      _endpoint,
      decode: _id,
      onLateSuccess: (_) => called = true,
    );
    slow.complete(http.Response('{"error":"nope"}', 500));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(called, isFalse);
  });

  test('debug log never contains secrets by default', () async {
    final log = <String>[];
    final client = _client(
      (_) async => http.Response('{"rtcToken":"rtc-secret-value"}', 200),
      log: log,
    );
    await client.sendJson(
      _endpoint,
      body: <String, dynamic>{'password': 'pw-secret-value'},
      decode: _id,
    );
    final all = log.join('\n');
    expect(all, isNot(contains('app-secret-value')));
    expect(all, isNot(contains('user-token-value')));
    expect(all, isNot(contains('pw-secret-value')));
    expect(all, isNot(contains('rtc-secret-value')));
    expect(all, contains('--> POST'));
  });
}
