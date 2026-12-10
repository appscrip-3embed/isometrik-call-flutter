## Unreleased

### Breaking changes

* `IsometrikRoutedMeetingEvent` has a new subclass,
  `IsometrikRoutedVideoUpgradeCancelled` (the caller withdrew a video
  request). Exhaustive `switch` statements over router events need a case.
* `IsometrikCallController` no longer calls `notifyListeners()` every second
  for the call timer. Listen to `controller.callDuration`
  (`ValueListenable<Duration>`) for a ticking timer; `connectedAt` and
  `IsometrikCallController.formatDuration` are public.
* `IsometrikCallConfiguration.toNativeMap()` no longer contains `appSecret`,
  `userSecret`, `licenseKey`, `keysetId`, `accountId` or `projectId`; REST and
  MQTT run in Dart, the native layer never needed them.
* Platform interface: `endCurrentCall({callId, reason})`, and new
  `startCallTone` / `stopCallTone` / `startOngoingCallService` /
  `stopOngoingCallService`. Custom `IsometrikFlutterCallPlatform`
  implementations must add them (the defaults throw `UnimplementedError`).
* Group calls: one invitee declining no longer ends the caller's call; the
  caller sees "<name> declined" instead. 1:1 behaviour is unchanged.
* `IsometrikCallPageConfig.showEncryptionLabel` now defaults to `false`
  (the call is not end-to-end encrypted, so the label was misleading) and is
  deprecated together with `encryptionLabelText` and `showMeetingIdDebug`.
* `IsometrikCallConfiguration.videoCallOption` is deprecated: use
  `videoUpgradeMode` (`false` still maps to `disabled`).

### Calls

* **Video upgrade modes** — `IsometrikCallConfiguration.videoUpgradeMode`:
  `requestApproval` (WhatsApp: the other person accepts; 30 s timeout,
  cancellable, both asking at once switches straight away), `direct`
  (Teams / Meet: the camera just turns on) or `disabled`. Group calls always
  switch directly. Controller: `toggleCamera()`, `canToggleCamera`,
  `isVideoUpgradePending`, `cancelVideoUpgradeRequest()`.
* **Call sounds** — ringback while the other phone rings, busy tone when
  declined and a short tone when the other side hangs up, on iOS and Android
  (`IsometrikCallSounds`, all on by default).
* **Call log** — `IsometrikCallSdk.callLog` emits one `IsometrikCallLogEntry`
  per finished call: direction, `completed` / `cancelled` / `declined` /
  `noAnswer` / `missed` / `answeredElsewhere` / `failed`, start / connect /
  end times, video, group, peer.
* **iOS Recents** — CallKit calls appear in the Phone app's Recents with the
  right outcome (missed, answered elsewhere, declined elsewhere)
  (`includeCallsInRecents`, `callKitIconTemplateImageName`). Call events are
  recorded in the PushKit diagnostics buffer as `call_event` rows.
* **Android ongoing call** — microphone foreground service with a call-style
  "Ongoing call" notification, a chronometer and a **Hang up** action, so the
  other side keeps hearing you when the app is in the background
  (`androidOngoingCallNotification`). The camera pauses in the background on
  both platforms and resumes on return.
* `IsometrikCallSdk.startGroupCall` and `joinCall` return a ready
  `IsometrikCallController`, like `startCall`.
* Call waiting: ending one call never hangs up the other; the no-answer timer
  only ends the call that is ringing.
* A call answered on another device, or ended by the server, is no longer
  rejected or left a second time when the native end event echoes back.

### UI

* **Theming** — `IsometrikCallTheme` (colours, fonts, text styles, radii,
  spacing, control size, avatar palette, maximum text scale) and
  `IsometrikCallStrings` (every user-visible string, for localization) on
  `IsometrikCallPageConfig` and `IsometrikIncomingCallPage`.
  `IsometrikCallTheme.fromColorScheme` follows the app's colours.
  `IsometrikCallThemeScope` exposes both to custom builders.
* **Group grid** — `IsometrikParticipantGrid` / `IsometrikGridLayout`: 2–8
  people share the screen with no scrolling (short row on top, rows of up to
  four in landscape), 9+ scroll, and your own tile floats in the corner once
  it scrolls. Tiles show the name, a muted badge and a speaking border; group
  audio calls use the same grid with avatars.
* Notices for "<name> joined / left / declined", "Video request declined",
  "No answer to your video request".
* Redesigned video request card and an "Asking to switch to video…" chip with
  Cancel.
* Accessibility labels on every control; text scale capped so large fonts do
  not break the layout.
* `headerBuilder`, `statusTextStyle`, `peerNameTextStyle` and
  `showVideoUpgradeButton` are now honoured.

### Security & privacy

* SDK logging goes through `IsometrikLog` (level + sink). RTC tokens, user
  tokens, secrets and license keys are redacted; release builds only log
  warnings and errors. `debugLogFullSecrets` is ignored in release builds.
* RTC tokens are no longer passed to native code or shown on the incoming
  call metadata.
* The camera is no longer opened for audio calls.
* REST calls time out (`httpTimeout`, default 20 s) instead of hanging.
* MQTT over TLS: `mqttUseTls` (use with the broker's TLS port).
* iOS privacy manifest declares `UserDefaults` (CA92.1) and is bundled.
* Android: `USE_FULL_SCREEN_INTENT` and `MODIFY_AUDIO_SETTINGS` declared,
  pending native events capped, a permission request no longer hangs when the
  Activity goes away.

### Fixes

* Android: rotating the screen (or leaving the Activity) no longer silences
  an incoming call or cancels its no-answer timer.
* Android notification text is localizable (`nativeStrings`).
* Speaker routing uses LiveKit's `setSpeakerOutputPreferred` (the old API is
  deprecated).

### Earlier in this release

* WhatsApp-style call controls: one frosted pill with round buttons
  (screen share · audio · camera · mic · end).
* Audio output picker: with AirPods / Bluetooth / wired / car audio connected,
  the audio button lists outputs to switch between (iOS and Android). New
  native methods `getAudioRoutes` / `setAudioRoute` and an `audioRoutesChanged`
  event. Config: `showAudioRoutePicker`.
* Add people mid-call: top-right button opens "Add people" (1:1) or the
  participants sheet with Connected / Not connected lists (group). New APIs:
  `fetchMeetingMembers`, `fetchEligibleMeetingMembers`, `addMeetingMembers`.
  Off by default — enable with `IsometrikCallPageConfig(allowAddParticipants: true)`.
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
