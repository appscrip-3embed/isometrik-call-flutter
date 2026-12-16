import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';

IsometrikCallConfiguration _config({
  bool videoCallOption = true,
  IsometrikVideoUpgradeMode mode = IsometrikVideoUpgradeMode.requestApproval,
  IsometrikCallSounds sounds = const IsometrikCallSounds(),
}) => IsometrikCallConfiguration(
  accountId: 'acc',
  projectId: 'proj',
  keysetId: 'keyset-secret',
  licenseKey: 'license-secret',
  appSecret: 'app-secret',
  userSecret: 'user-secret',
  // ignore: deprecated_member_use_from_same_package
  videoCallOption: videoCallOption,
  videoUpgradeMode: mode,
  callSounds: sounds,
);

void main() {
  test('defaults: WhatsApp-style video requests, all tones, Recents on', () {
    final c = _config();
    expect(c.videoUpgradeMode, IsometrikVideoUpgradeMode.requestApproval);
    expect(
      c.effectiveVideoUpgradeMode,
      IsometrikVideoUpgradeMode.requestApproval,
    );
    expect(c.callSounds.ringback, isTrue);
    expect(c.callSounds.busy, isTrue);
    expect(c.callSounds.callEnded, isTrue);
    expect(c.includeCallsInRecents, isTrue);
    expect(c.androidOngoingCallNotification, isTrue);
    expect(c.httpTimeout, const Duration(seconds: 20));
    // Off: the whole app would be reachable over the lock screen.
    expect(c.androidShowCallOverLockScreen, isFalse);
    expect(c.toNativeMap()['androidShowCallOverLockScreen'], isFalse);
  });

  test('legacy videoCallOption: false disables video upgrades', () {
    final c = _config(
      videoCallOption: false,
      mode: IsometrikVideoUpgradeMode.direct,
    );
    expect(c.effectiveVideoUpgradeMode, IsometrikVideoUpgradeMode.disabled);
  });

  test('direct mode passes through', () {
    expect(
      _config(mode: IsometrikVideoUpgradeMode.direct).effectiveVideoUpgradeMode,
      IsometrikVideoUpgradeMode.direct,
    );
  });

  test('toNativeMap never carries secrets', () {
    final map = _config().toNativeMap();
    final flat = map.toString();
    for (final secret in <String>[
      'app-secret',
      'user-secret',
      'license-secret',
      'keyset-secret',
    ]) {
      expect(flat, isNot(contains(secret)), reason: secret);
    }
    expect(map['videoUpgradeMode'], 'requestApproval');
    expect(map['strings'], isA<Map<String, String>>());
    expect((map['strings'] as Map)['hangUp'], 'Hang up');
  });

  test('IsometrikCallSounds.none turns every tone off', () {
    expect(const IsometrikCallSounds.none().toMap(), <String, dynamic>{
      'ringback': false,
      'busy': false,
      'callEnded': false,
    });
  });

  test('native strings can be localized', () {
    const strings = IsometrikNativeCallStrings(hangUp: 'Raccrocher');
    expect(strings.toMap()['hangUp'], 'Raccrocher');
    expect(strings.toMap()['accept'], 'Answer');
  });
}
