import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _FakePlatform extends IsometrikFlutterCallPlatform
    with MockPlatformInterfaceMixin {
  _FakePlatform(this.androidId);

  final String? androidId;
  int requests = 0;

  @override
  Future<String?> getAndroidId() async {
    requests++;
    return androidId;
  }
}

/// `device_info_plus` answer with only the fields its Android model needs.
const _buildId = 'UP1A.231005.007';
Map<String, Object?> _androidDeviceInfo() => <String, Object?>{
  'version': <String, Object?>{
    'sdkInt': 34,
    'release': '14',
    'previewSdkInt': 0,
    'incremental': '',
    'codename': 'REL',
    'baseOS': '',
    'securityPatch': '',
  },
  'board': '',
  'bootloader': '',
  'brand': '',
  'device': '',
  'display': '',
  'fingerprint': '',
  'hardware': '',
  'host': '',
  'id': _buildId,
  'manufacturer': '',
  'model': '',
  'product': '',
  'name': '',
  'supported32BitAbis': <String>[],
  'supported64BitAbis': <String>[],
  'supportedAbis': <String>[],
  'tags': '',
  'time': 0,
  'type': '',
  'isPhysicalDevice': true,
  'freeDiskSize': 0,
  'totalDiskSize': 0,
  'systemFeatures': <String>[],
  'isLowRamDevice': false,
  'physicalRamSize': 0,
  'availableRamSize': 0,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const deviceInfoChannel = MethodChannel(
    'dev.fluttercommunity.plus/device_info',
  );

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    IsometrikDeviceId.instance.clearCache();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          deviceInfoChannel,
          (call) async => _androidDeviceInfo(),
        );
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    IsometrikDeviceId.instance.clearCache();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(deviceInfoChannel, null);
  });

  test('Android uses ANDROID_ID, not the shared Build.ID', () async {
    final platform = _FakePlatform('5f1c2e9ab0d34c71');
    IsometrikFlutterCallPlatform.instance = platform;

    expect(await IsometrikDeviceId.instance.resolve(), '5f1c2e9ab0d34c71');
    // Cached: one native round trip.
    expect(await IsometrikDeviceId.instance.resolve(), '5f1c2e9ab0d34c71');
    expect(platform.requests, 1);
  });

  test('Android without ANDROID_ID falls back to Build.ID', () async {
    IsometrikFlutterCallPlatform.instance = _FakePlatform(null);

    expect(await IsometrikDeviceId.instance.resolve(), _buildId);
  });

  test('a failing native bridge falls back instead of throwing', () async {
    IsometrikFlutterCallPlatform.instance = _ThrowingPlatform();

    expect(await IsometrikDeviceId.instance.resolve(), _buildId);
  });
}

class _ThrowingPlatform extends IsometrikFlutterCallPlatform
    with MockPlatformInterfaceMixin {
  @override
  Future<String?> getAndroidId() =>
      throw PlatformException(code: 'unavailable');
}
