import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';

import '../configuration/isometrik_call_configuration.dart';
import '../models/models.dart';
import '../utils/isometrik_log.dart';

/// Mirrors Swift `ISMMQTTManager` + `handleTheMeetingEvents` decoding.
///
/// Subscribes to the user's `Message` and `Status` topics and emits every
/// decoded payload on [meetingEvents]. Reconnects automatically and
/// resubscribes after a reconnect.
class IsometrikMqttService {
  IsometrikMqttService();

  static const String _tag = 'Mqtt';

  MqttServerClient? _client;
  StreamSubscription<List<MqttReceivedMessage<MqttMessage>>>? _updatesSub;
  String _userClientId = '';
  IsometrikCallConfiguration? _config;
  final StreamController<IsometrikMeeting> _meetingController =
      StreamController<IsometrikMeeting>.broadcast();

  /// Decoded meeting events from MQTT payload (same JSON as Swift `ISMMeeting`).
  Stream<IsometrikMeeting> get meetingEvents => _meetingController.stream;

  bool hasConnected = false;

  /// Whether the broker socket is up (stricter than [hasConnected], which can
  /// stay true after the OS drops the connection in the background).
  bool get isBrokerConnected =>
      _client?.connectionStatus?.state == MqttConnectionState.connected;

  /// Swift: `connect(clientId:)` uses `clientId + deviceId` as MQTT client id.
  Future<void> connect({
    required IsometrikCallConfiguration configuration,
    required String userClientId,
    required String deviceId,
  }) async {
    final existing = _client;
    if (existing != null &&
        isBrokerConnected &&
        _userClientId == userClientId &&
        _config?.mqttHost == configuration.mqttHost &&
        _config?.mqttPort == configuration.mqttPort) {
      IsometrikLog.i(_tag, 'connect skipped — broker already up');
      return;
    }
    await disconnect();
    _config = configuration;
    _userClientId = userClientId;
    final fullClientId = '$userClientId{CALL}$deviceId';
    final username = '2${configuration.accountId}${configuration.projectId}';
    final password = '${configuration.licenseKey}${configuration.keysetId}';

    final client = MqttServerClient.withPort(
      configuration.mqttHost,
      fullClientId,
      configuration.mqttPort,
    );
    client.logging(on: false);
    client.secure = configuration.mqttUseTls;
    client.keepAlivePeriod = 60;
    client.autoReconnect = true;
    client.resubscribeOnAutoReconnect = true;
    client.onAutoReconnect = () => IsometrikLog.i(_tag, 'auto-reconnecting');
    client.onAutoReconnected = () {
      hasConnected = true;
      IsometrikLog.i(_tag, 'auto-reconnected');
    };
    client.onDisconnected = () {
      hasConnected = false;
      IsometrikLog.i(_tag, 'disconnected (autoReconnect=${client.autoReconnect})');
    };

    _client = client;

    final MqttClientConnectionStatus? status;
    try {
      status = await client.connect(username, password);
    } catch (e) {
      hasConnected = false;
      _client = null;
      IsometrikLog.w(_tag, 'connect failed', e);
      rethrow;
    }
    if (status?.state != MqttConnectionState.connected) {
      hasConnected = false;
      _client = null;
      throw StateError('MQTT connect failed: ${status?.state}');
    }
    if (!configuration.mqttUseTls) {
      IsometrikLog.w(
        _tag,
        'connected without TLS — set mqttUseTls (and the TLS port) to encrypt '
        'broker credentials and call signalling',
      );
    }

    client.subscribe(_messageTopic(configuration), MqttQos.atMostOnce);
    client.subscribe(_statusTopic(configuration), MqttQos.atMostOnce);
    hasConnected = true;

    _updatesSub = client.updates?.listen((events) {
      // One batch can carry several publishes; handle every one of them.
      for (final rec in events) {
        final message = rec.payload;
        if (message is! MqttPublishMessage) continue;
        // mqtt_client hands out a typed_data.Uint8Buffer, not a Uint8List.
        handlePayload(Uint8List.fromList(message.payload.message));
      }
    });
  }

  String _messageTopic(IsometrikCallConfiguration cfg) =>
      '/${cfg.accountId}/${cfg.projectId}/Message/$_userClientId';

  String _statusTopic(IsometrikCallConfiguration cfg) =>
      '/${cfg.accountId}/${cfg.projectId}/Status/$_userClientId';

  /// Decodes one MQTT payload and emits it on [meetingEvents].
  /// Malformed payloads are logged and dropped.
  @visibleForTesting
  void handlePayload(Uint8List payload) {
    try {
      final decoded = jsonDecode(utf8.decode(payload));
      if (decoded is! Map) {
        IsometrikLog.w(_tag, 'ignored non-object payload');
        return;
      }
      final meeting = IsometrikMeeting.fromJson(
        Map<String, dynamic>.from(decoded),
      );
      if (!_meetingController.isClosed) _meetingController.add(meeting);
    } catch (e) {
      IsometrikLog.w(_tag, 'ignored malformed payload', e);
    }
  }

  /// Swift `unSubscribe`.
  Future<void> unsubscribe() async {
    final c = _client;
    final cfg = _config;
    if (c == null || cfg == null || _userClientId.isEmpty) {
      return;
    }
    try {
      c.unsubscribe(_messageTopic(cfg));
      c.unsubscribe(_statusTopic(cfg));
    } catch (_) {}
  }

  Future<void> disconnect() async {
    await _updatesSub?.cancel();
    _updatesSub = null;
    await unsubscribe();
    try {
      _client?.disconnect();
    } catch (_) {}
    _client = null;
    _config = null;
    _userClientId = '';
    hasConnected = false;
  }

  Future<void> dispose() async {
    await disconnect();
    await _meetingController.close();
  }
}
