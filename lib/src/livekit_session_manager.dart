import 'dart:async';

import 'package:livekit_client/livekit_client.dart';

/// Small wrapper over LiveKit room lifecycle to keep host apps simple.
///
/// Defaults follow [LiveKit Flutter guidance](https://docs.livekit.io/transport/sdk-platforms/flutter/):
/// `adaptiveStream` / `dynacast`, and **microphone enabled on fast connect** — the SDK’s
/// [FastConnectOptions] defaults `microphone` to **false**, which breaks background / CallKit
/// answer flows if you never republish audio in time.
class IsometrikLiveKitSessionManager {
  Room? _room;

  Room? get currentRoom => _room;

  /// Screen-share capture used for calls. `useiOSBroadcastExtension` must be
  /// on the **room defaults**: on iOS LiveKit publishes from its own
  /// broadcast-started listener, which reads only the room defaults.
  static const ScreenShareCaptureOptions screenShareCaptureOptions =
      ScreenShareCaptureOptions(
        useiOSBroadcastExtension: true,
        params: VideoParameters(dimensions: VideoDimensionsPresets.h720_169),
      );

  /// Room created by [prepare], used by the next [connect].
  Room? _prepared;

  /// Warms up the connection (DNS, TLS, region) while an outgoing call rings,
  /// without joining the room, so [connect] is faster once it is answered.
  /// Best effort: errors are ignored.
  Future<void> prepare({
    required String url,
    required String token,
    RoomOptions? roomOptions,
  }) async {
    if (_room != null || _prepared != null) return;
    final room = Room(roomOptions: roomOptions ?? _defaultRoomOptions);
    _prepared = room;
    try {
      await room.prepareConnection(url, token);
    } catch (_) {}
  }

  static const RoomOptions _defaultRoomOptions = RoomOptions(
    adaptiveStream: true,
    dynacast: true,
    defaultScreenShareCaptureOptions: screenShareCaptureOptions,
    defaultVideoPublishOptions: VideoPublishOptions(
      screenShareEncoding: VideoEncoding(
        maxBitrate: 2 * 1000 * 1000,
        maxFramerate: 15,
      ),
    ),
  );

  Future<Room> connect({
    required String url,
    required String token,
    RoomOptions? roomOptions,
    FastConnectOptions? fastConnectOptions,

    /// When true, request camera during fast connect (video calls). Requires camera permission first.
    bool fastPublishCamera = false,
  }) async {
    final prepared = _prepared;
    _prepared = null;
    final effectiveFast =
        fastConnectOptions ??
        FastConnectOptions(
          microphone: const TrackOption(enabled: true),
          camera: TrackOption(enabled: fastPublishCamera),
        );
    // Reuse the warmed-up room unless the caller asked for other options.
    final room = roomOptions == null && prepared != null
        ? prepared
        : Room(roomOptions: roomOptions ?? _defaultRoomOptions);
    if (!identical(room, prepared)) unawaited(prepared?.dispose());
    await room.connect(url, token, fastConnectOptions: effectiveFast);
    _room = room;
    return room;
  }

  Future<void> disconnect() async {
    final prepared = _prepared;
    _prepared = null;
    if (prepared != null) unawaited(prepared.dispose());
    await _room?.disconnect();
    _room = null;
  }
}
