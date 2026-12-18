import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../utils/isometrik_log.dart';
import 'isometrik_api_error.dart';
import 'isometrik_endpoints.dart';

typedef IsometrikHeaderProvider = Map<String, String> Function();

/// Optional hook for example apps / debugging (request + response lines).
typedef IsometrikHttpDebugLog = void Function(String line);

/// Thin HTTP client mirroring Swift `ISMCallAPIManager.sendRequest` (without UI loader).
class IsometrikHttpClient {
  IsometrikHttpClient({
    required this.baseUrl,
    required this.meetingHeaders,
    required this.authHeaders,
    http.Client? httpClient,
    this.debugLog,
    bool debugLogFullSecrets = false,
    this.timeout = const Duration(seconds: 20),
    this.onUnauthorized,
  }) : _client = httpClient ?? http.Client(),
       // Never print secrets from a release build, whatever the host passed.
       debugLogFullSecrets = debugLogFullSecrets && !kReleaseMode;

  final String baseUrl;
  final IsometrikHeaderProvider meetingHeaders;
  final IsometrikHeaderProvider authHeaders;
  final IsometrikHttpDebugLog? debugLog;

  /// When true with [debugLog], logs **full** header values and bodies (passwords, tokens).
  /// **Never enable in production** or in builds whose logs may be collected.
  /// Ignored (forced `false`) in release builds.
  final bool debugLogFullSecrets;

  /// Per-request timeout; a timed-out request returns [IsometrikNetworkError].
  final Duration timeout;

  /// Called when a request sent with the user's token (meeting headers)
  /// returns 401: the session expired. Auth requests (login) never call it.
  final void Function(IsometrikApiError error)? onUnauthorized;
  final http.Client _client;

  static const int _maxBodyLogChars = 4000;

  static final JsonEncoder _prettyJson = JsonEncoder.withIndent('  ');

  void _log(String line) => debugLog?.call(line);

  /// Sends [endpoint] and decodes a 2xx body with [decode].
  ///
  /// A request that times out may still reach the server. Pass
  /// [onLateSuccess] for requests that create state (a meeting, an accept): it
  /// runs if the timed-out request later succeeds, so the caller can undo it.
  Future<IsometrikResult<T>> sendJson<T>(
    IsometrikEndpoint endpoint, {
    Object? body,
    required T Function(Map<String, dynamic> json) decode,
    bool useMeetingHeaders = true,
    void Function(T data)? onLateSuccess,
  }) async {
    final uri = endpoint.resolveUri(baseUrl);
    final headers = <String, String>{
      'Content-Type': 'application/json',
      if (useMeetingHeaders) ...meetingHeaders(),
      if (!useMeetingHeaders) ...authHeaders(),
    };

    final String? bodyStr = body == null ? null : jsonEncode(body);
    if (debugLogFullSecrets) {
      _log(
        '[SECRET DEBUG] --> ${endpoint.method.name.toUpperCase()} $uri\n'
        'headers (full JSON — rotate credentials if this log leaves your machine):\n'
        '${_prettyJson.convert(headers)}\n'
        'body (full): ${bodyStr ?? "(no body)"}',
      );
    } else {
      _log(
        '--> ${endpoint.method.name.toUpperCase()} $uri\n'
        'header names: ${headers.keys.join(", ")}\n'
        '${_describeHeadersForDebug(headers)}\n'
        '${bodyStr == null ? "(no body)" : "body: ${_truncate(IsometrikLog.redact(bodyStr))}"}',
      );
    }

    late http.Response response;
    final Future<http.Response> request = _send(
      endpoint.method,
      uri,
      headers,
      bodyStr,
    );
    try {
      response = await request.timeout(timeout);
    } on TimeoutException {
      _log('<-- TIMEOUT after ${timeout.inSeconds}s');
      if (onLateSuccess != null) {
        unawaited(
          request
              .then<void>((late) {
                if (late.statusCode < 200 || late.statusCode >= 300) return;
                final raw = utf8.decode(late.bodyBytes);
                _log('<-- LATE ${late.statusCode} after timeout');
                onLateSuccess(
                  decode(
                    raw.trim().isEmpty
                        ? <String, dynamic>{}
                        : jsonDecode(raw) as Map<String, dynamic>,
                  ),
                );
              }, onError: (Object _) {})
              .catchError((Object _) {}),
        );
      }
      return const IsometrikFailure(IsometrikNetworkError('Request timed out'));
    } catch (e) {
      _log('<-- ERROR $e');
      return IsometrikFailure(IsometrikNetworkError(e.toString()));
    }

    final String raw = utf8.decode(response.bodyBytes);
    if (debugLogFullSecrets) {
      _log(
        '[SECRET DEBUG] <-- ${response.statusCode} ${response.reasonPhrase ?? ""}\n'
        'body (full): $raw',
      );
    } else {
      _log(
        '<-- ${response.statusCode} ${response.reasonPhrase ?? ""}\n'
        '${_truncate(IsometrikLog.redact(raw))}',
      );
    }

    if (response.statusCode >= 200 && response.statusCode < 300) {
      try {
        // 204 / empty 2xx bodies decode as an empty object.
        final map = raw.trim().isEmpty
            ? <String, dynamic>{}
            : jsonDecode(raw) as Map<String, dynamic>;
        return IsometrikSuccess(decode(map));
      } catch (e) {
        return IsometrikFailure(IsometrikDecodingError(e));
      }
    }

    // Prefer API body (`error`, `errorCode`) for any non-2xx — e.g. 404 authenticate:
    // `{"error":"User not found.","errorCode":1}` (see swagger Error_404_authenticate_user).
    final IsometrikApiError error =
        _tryParseServerErrorBody(raw, response.statusCode) ??
        IsometrikHttpError(response.statusCode);
    if (response.statusCode == 401 && useMeetingHeaders) {
      onUnauthorized?.call(error);
    }
    return IsometrikFailure(error);
  }

  /// PUTs raw [bytes] to a presigned upload [url] (HTTPS only; no
  /// Isometrik headers are sent there).
  Future<IsometrikResult<Null>> putBinary(
    String url,
    List<int> bytes, {
    String? contentType,
  }) async {
    final Uri uri;
    try {
      uri = Uri.parse(url);
    } catch (_) {
      return const IsometrikFailure(
        IsometrikServerMessageError('Presigned upload URL is invalid.'),
      );
    }
    if (uri.scheme != 'https') {
      return const IsometrikFailure(
        IsometrikServerMessageError('Presigned upload URL must use HTTPS.'),
      );
    }
    _log('--> PUT ${uri.replace(query: '')} (${bytes.length} bytes)');
    try {
      final response = await _client
          .put(
            uri,
            headers: <String, String>{'Content-Type': ?contentType},
            body: bytes,
          )
          .timeout(timeout);
      _log('<-- ${response.statusCode} (upload)');
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return IsometrikFailure(IsometrikHttpError(response.statusCode));
      }
      return const IsometrikSuccess<Null>(null);
    } on TimeoutException {
      return const IsometrikFailure(IsometrikNetworkError('Upload timed out'));
    } catch (e) {
      return IsometrikFailure(IsometrikNetworkError(e.toString()));
    }
  }

  Future<http.Response> _send(
    IsometrikHttpMethod method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) {
    return switch (method) {
      IsometrikHttpMethod.get => _client.get(uri, headers: headers),
      IsometrikHttpMethod.post => _client.post(
        uri,
        headers: headers,
        body: body,
      ),
      IsometrikHttpMethod.put => _client.put(uri, headers: headers, body: body),
      IsometrikHttpMethod.delete => _client.delete(uri, headers: headers),
      IsometrikHttpMethod.patch => _client.patch(
        uri,
        headers: headers,
        body: body,
      ),
    };
  }

  /// Swagger: `error` + optional `errorCode` on failed requests. Client
  /// errors (4xx other than 429) also fall back to `msg` / `message`, e.g.
  /// `404 {"msg":"No meetings found."}`; server errors keep
  /// [IsometrikHttpError] unless they carry `error`, so they stay retryable.
  static IsometrikApiError? _tryParseServerErrorBody(
    String raw,
    int statusCode,
  ) {
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        return null;
      }
      final bool clientError =
          statusCode >= 400 && statusCode < 500 && statusCode != 429;
      String? text(Object? v) => v is String && v.trim().isNotEmpty ? v : null;
      final String? msg =
          text(decoded['error']) ??
          (clientError
              ? text(decoded['msg']) ?? text(decoded['message'])
              : null);
      if (msg == null) {
        return null;
      }
      final Object? code = decoded['errorCode'];
      final String suffix = code != null ? ' (errorCode: $code)' : '';
      return IsometrikServerMessageError('$msg$suffix', statusCode: statusCode);
    } catch (_) {
      return null;
    }
  }

  /// Shows every header is non-empty without logging secret values (length-only for secrets).
  static String _describeHeadersForDebug(Map<String, String> headers) {
    final List<String> parts = <String>[];
    for (final MapEntry<String, String> e in headers.entries) {
      final String k = e.key;
      final String v = e.value;
      if (k == 'Content-Type') {
        parts.add('$k=$v');
      } else {
        parts.add('$k=*** ${v.length} chars');
      }
    }
    return 'header values: ${parts.join('; ')}';
  }

  void close() {
    _client.close();
  }

  static String _truncate(String s) {
    if (s.length <= _maxBodyLogChars) {
      return s;
    }
    return '${s.substring(0, _maxBodyLogChars)}… [truncated ${s.length - _maxBodyLogChars} chars]';
  }
}
