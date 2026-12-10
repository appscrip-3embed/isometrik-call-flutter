import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';

void main() {
  group('IsometrikLog.redact', () {
    test('masks JSON secret values', () {
      const input =
          '{"rtcToken":"abc.def","appSecret":"s3cr3t","meetingId":"m1"}';
      final out = IsometrikLog.redact(input);
      expect(out, isNot(contains('abc.def')));
      expect(out, isNot(contains('s3cr3t')));
      expect(out, contains('"meetingId":"m1"'));
    });

    test('masks key=value pairs, case-insensitively', () {
      final out = IsometrikLog.redact('userToken=tok123 LicenseKey: lk-9 x=1');
      expect(out, isNot(contains('tok123')));
      expect(out, isNot(contains('lk-9')));
      expect(out, contains('x=1'));
    });

    test('masks bare JWTs', () {
      const jwt =
          'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N';
      expect(IsometrikLog.redact('token $jwt end'), 'token <redacted-jwt> end');
    });

    test('leaves ordinary text alone', () {
      expect(IsometrikLog.redact(''), '');
      expect(
        IsometrikLog.redact('call m1 connected'),
        'call m1 connected',
      );
    });
  });

  group('IsometrikLog levels and sink', () {
    late IsometrikLogLevel savedLevel;
    late IsometrikLogSink savedSink;
    final lines = <String>[];

    setUp(() {
      savedLevel = IsometrikLog.level;
      savedSink = IsometrikLog.sink;
      lines.clear();
      IsometrikLog.sink = (level, tag, message, {error, stackTrace}) =>
          lines.add('${level.name}|$tag|$message|${error ?? ''}');
    });

    tearDown(() {
      IsometrikLog.level = savedLevel;
      IsometrikLog.sink = savedSink;
    });

    test('drops lines below the level', () {
      IsometrikLog.level = IsometrikLogLevel.warning;
      IsometrikLog.d('T', 'debug');
      IsometrikLog.i('T', 'info');
      IsometrikLog.w('T', 'warn');
      IsometrikLog.e('T', 'error');
      expect(lines, <String>['warning|T|warn|', 'error|T|error|']);
    });

    test('none silences everything', () {
      IsometrikLog.level = IsometrikLogLevel.none;
      IsometrikLog.e('T', 'error');
      expect(lines, isEmpty);
      expect(IsometrikLog.isEnabled(IsometrikLogLevel.none), isFalse);
    });

    test('redacts messages and errors before the sink', () {
      IsometrikLog.level = IsometrikLogLevel.verbose;
      IsometrikLog.v('T', 'payload {"rtcToken":"secret-1"}');
      IsometrikLog.w('T', 'failed', Exception('appSecret=secret-2'));
      expect(lines.join('\n'), isNot(contains('secret-1')));
      expect(lines.join('\n'), isNot(contains('secret-2')));
    });
  });
}
