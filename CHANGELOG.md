## Unreleased

* Camera off now shows an avatar + name tile (theme-aware, with a speaking
  indicator) instead of a frozen last frame. Muted camera tracks are no
  longer rendered. New `IsometrikCallPageConfig`: `localDisplayName`,
  `localAvatarUrl`, `cameraOffBackgroundColor`, `cameraOffAccentColor`.
* iOS with `usePushKit: false`: MQTT incoming calls now ring in-app via
  `IsometrikIncomingCallPage` (`enableAutoCallHandling(onShowIncomingCall:)`).
  Before, they were registered but no UI was shown.
* Screen sharing in 1:1 and group calls (audio and video). Android adds a
  `mediaProjection` foreground service (needed on API 34+). iOS uses the host
  app's ReplayKit Broadcast Extension.
* Call page: remote screen share layout, "You're sharing" banner, share control.
* Camera tiles ignore screen-share tracks.
* Call UI now refreshes on LiveKit track events instead of waiting for the 1s timer.

## 0.0.1

* TODO: Describe initial release.
