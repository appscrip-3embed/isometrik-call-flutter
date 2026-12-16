import 'package:flutter/foundation.dart';

/// Severity of an [IsometrikLog] line.
enum IsometrikLogLevel { verbose, debug, info, warning, error, none }

/// Receives every SDK log line at or above [IsometrikLog.level].
///
/// [tag] is the emitting component (e.g. `CallSdk`, `CallController`).
/// [message] is already redacted — tokens and secrets never reach a sink.
typedef IsometrikLogSink =
    void Function(
      IsometrikLogLevel level,
      String tag,
      String message, {
      Object? error,
      StackTrace? stackTrace,
    });

/// Central SDK logger.
///
/// * Debug builds log from [IsometrikLogLevel.debug]; release / profile builds
///   only log warnings and errors, so call metadata does not end up in device
///   logs of shipped apps.
/// * Every message passes through [redact]: RTC tokens, user tokens, secrets
///   and license keys are masked before any sink sees them.
/// * Route lines to your crash / analytics tooling with [sink].
///
/// ```dart
/// IsometrikLog.level = IsometrikLogLevel.info;
/// IsometrikLog.sink = (level, tag, message, {error, stackTrace}) =>
///     myLogger.log('$tag: $message', error: error);
/// ```
abstract final class IsometrikLog {
  /// Lines below this level are dropped.
  static IsometrikLogLevel level = kReleaseMode
      ? IsometrikLogLevel.warning
      : IsometrikLogLevel.debug;

  /// Destination for log lines. Defaults to [debugPrint].
  static IsometrikLogSink sink = _defaultSink;

  static void v(String tag, String message) =>
      _log(IsometrikLogLevel.verbose, tag, message);

  static void d(String tag, String message) =>
      _log(IsometrikLogLevel.debug, tag, message);

  static void i(String tag, String message) =>
      _log(IsometrikLogLevel.info, tag, message);

  static void w(String tag, String message, [Object? error]) =>
      _log(IsometrikLogLevel.warning, tag, message, error: error);

  static void e(
    String tag,
    String message, [
    Object? error,
    StackTrace? stackTrace,
  ]) => _log(
    IsometrikLogLevel.error,
    tag,
    message,
    error: error,
    stackTrace: stackTrace,
  );

  static bool isEnabled(IsometrikLogLevel l) =>
      l != IsometrikLogLevel.none && l.index >= level.index;

  static void _log(
    IsometrikLogLevel l,
    String tag,
    String message, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    if (!isEnabled(l)) return;
    sink(
      l,
      tag,
      redact(message),
      error: error == null ? null : redact(error.toString()),
      stackTrace: stackTrace,
    );
  }

  static void _defaultSink(
    IsometrikLogLevel level,
    String tag,
    String message, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    final suffix = error == null ? '' : ' | $error';
    debugPrint(
      '[Isometrik][${level.name.toUpperCase()}][$tag] $message$suffix',
    );
  }

  /// JSON keys / header names whose values are masked by [redact].
  static const Set<String> sensitiveKeys = <String>{
    'rtcToken',
    'token',
    'roomToken',
    'userToken',
    'appSecret',
    'userSecret',
    'licenseKey',
    'password',
    'apnsDeviceToken',
  };

  static final RegExp _keyValuePattern = RegExp(
    '(["\']?(?:${sensitiveKeys.join('|')})["\']?\\s*[:=]\\s*)'
    '("[^"]*"|\'[^\']*\'|[^,}\\s]+)',
    caseSensitive: false,
  );

  // A JWT: three base64url segments, header starts with `eyJ`.
  static final RegExp _jwtPattern = RegExp(
    r'eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}',
  );

  /// Masks token / secret values in [input] (JSON, `key=value` and bare JWTs).
  static String redact(String input) {
    if (input.isEmpty) return input;
    var out = input.replaceAllMapped(
      _keyValuePattern,
      (m) => '${m[1]}<redacted>',
    );
    out = out.replaceAll(_jwtPattern, '<redacted-jwt>');
    return out;
  }
}
