import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';

import '../../isometrik_flutter_call_platform_interface.dart';
import '../utils/isometrik_log.dart';

/// Resolves a stable per-install device id (iOS: `identifierForVendor`,
/// Android: `Settings.Secure.ANDROID_ID`).
///
/// The backend tells devices apart by this id (meeting creation, MQTT client
/// id, push registrations), so it must differ between phones. Android's
/// `Build.ID` (`AndroidDeviceInfo.id`) is a firmware build label shared by
/// every phone on the same build; it is used only when ANDROID_ID is missing.
///
/// Works in every isolate the plugin is registered in, including the FCM
/// background isolate.
class IsometrikDeviceId {
  IsometrikDeviceId._();

  static final IsometrikDeviceId instance = IsometrikDeviceId._();

  static const String _tag = 'IsometrikDeviceId';

  String? _cached;

  Future<String> resolve() async {
    if (_cached != null) {
      return _cached!;
    }
    final plugin = DeviceInfoPlugin();
    if (kIsWeb) {
      _cached = 'web-${DateTime.now().millisecondsSinceEpoch}';
      return _cached!;
    }
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      final info = await plugin.iosInfo;
      _cached = info.identifierForVendor ?? 'ios-unknown';
      return _cached!;
    }
    if (defaultTargetPlatform == TargetPlatform.android) {
      final androidId = await _androidId();
      if (androidId != null) {
        _cached = androidId;
        return _cached!;
      }
      final info = await plugin.androidInfo;
      IsometrikLog.w(
        _tag,
        'ANDROID_ID unavailable; falling back to Build.ID, which other phones '
        'on the same firmware share',
      );
      _cached = info.id;
      return _cached!;
    }
    _cached = 'device-${defaultTargetPlatform.name}';
    return _cached!;
  }

  Future<String?> _androidId() async {
    try {
      final id = (await IsometrikFlutterCallPlatform.instance.getAndroidId())
          ?.trim();
      return (id == null || id.isEmpty) ? null : id;
    } catch (e) {
      IsometrikLog.w(_tag, 'getAndroidId failed', e);
      return null;
    }
  }

  /// Forgets the resolved id (tests).
  @visibleForTesting
  void clearCache() => _cached = null;
}
