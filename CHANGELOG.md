## Unreleased

Kept in step with the web SDK (`isometrik-call-sdk-web` 0.5.0); see
`SDK_PARITY.md`.

* **Session expiry** — new `IsometrikCallSdk.sessionExpired` stream. It fires
  once per session when a request made with the user's token returns 401.
  Log the user in again and call `updateUserSession`, which re-arms it.
  Login (auth-header) requests never trigger it, nor does `logout`.
* **Empty meetings list** — `getMeetings()` returns an empty list for the
  API's `404 "No meetings found."` instead of a failure.
* **Error details** — `IsometrikServerMessageError` has a new optional
  `statusCode`. Client errors (4xx except 429) whose body carries only `msg`
  / `message` now become `IsometrikServerMessageError` with that text, not a
  bare `IsometrikHttpError`. 5xx responses are unchanged and stay retryable.
* **Tolerant parsing** — `IsometrikMeetingAck`, `IsometrikCallMember`,
  `IsometrikDirectoryUser`, `IsometrikAuthSession` and the meetings / users
  lists accept numbers and booleans sent as strings (and the reverse)
  instead of failing with a decoding error. `IsometrikMeeting.fromJson`
  unwraps `{meeting: {...}}` (and `{data: {...}}` when there is no top-level
  meeting id); `IsometrikDirectoryUser.fromJson` unwraps `{user: {...}}` /
  `{data: {...}}`.
* **Group calls on v2 meetings** — `createMeetingWithMembers` / `startGroupCall`
  now create a v2 ("public") meeting (`POST /meetings/v2/meeting`), as the
  web SDK does. For those meetings the SDK leaves through
  `DELETE /meetings/v2/leave` and sends call signals over LiveKit data (topic
  `isometrik.call.control.v1`, `IsometrikCallSdk.publicCallControlTopic`)
  once the room is up, falling back to REST before that. Signals received
  on that topic are routed like MQTT `messagePublished` events, for v2
  meetings and for the current call (so a web-created group accepted here
  works). New `isPublicMeeting(meetingId)`.
* **Join a v2 meeting** — `joinMeeting(publicMeeting: true)` /
  `joinCall(publicMeeting: true)` join through `/meetings/v2/join` +
  `/meetings/v2/publish/start` (web `joinMeeting`) instead of
  `/meetings/v1/accept`. Default behaviour is unchanged.
* **Keep membership** — `IsometrikCallController.endCall(keepMembership: true)`
  only stops publishing (`POST /meetings/v1/publish/stop`, or v2), so the
  user can rejoin a scheduled call. New `IsometrikCallSdk.stopPublishing` and
  `leaveMeeting` (both pick the v1 or v2 route).
* **Backend-created meetings** — `IsometrikCallSdk.connectCall(meeting,
  publishingAlreadyStarted:)` returns a controller that joins the media room
  at once (web `connectToMeeting`). New controller flag
  `publishingAlreadyStarted` skips the `startPublishing` request.
* **Users** — `createUser(IsometrikCreateUserRequest)` (`POST /chat/user`) and
  `uploadUserProfileImage(bytes:, mimeType:, userIdentifier:)`: gets a
  presigned URL (`GET /chat/user/presignedurl/create`) and PUTs the image
  (HTTPS only; JPG / PNG / GIF / WebP up to 10 MB). Returns the image URL.
* **Faster answer** — an outgoing call warms up the LiveKit connection
  (`Room.prepareConnection`) while it rings (`IsometrikLiveKitSessionManager
  .prepare`). It does not join the room before the call is answered.

### Android fixes

* **Device id** — `IsometrikDeviceId` now returns `Settings.Secure.ANDROID_ID`
  on Android (new platform method `getAndroidId`). It used to return
  `AndroidDeviceInfo.id`, which is `Build.ID`: a firmware label shared by every
  phone on the same build. Two such phones looked like one device to the
  backend (meeting creator, MQTT client id, push registration), so calls
  between them did not ring. Falls back to `Build.ID`, with a warning, only
  when ANDROID_ID is missing. Hosts that pass their own `session.deviceId`
  should use the same value.
* **Audio mode** — answering no longer sets `MODE_IN_COMMUNICATION` before
  LiveKit starts. flutter_webrtc's AudioSwitch saved that forced mode as the
  one to restore, so the phone stayed in call mode after every answered call.
  After media connects, Android enters communication mode so remote audio
  plays following a notification or lock-screen answer. A connected headset
  or Bluetooth route is left in place.
* **Incoming metadata** — the ringing call's meeting payload is stored so
  Accept still has it after the process is restarted.
* **Ringtone** — the incoming notification is silent because the plugin
  already loops the ringtone; the two together rang twice on many phones.
* **Group detection** — a 1:1 call whose `meetingDescription` is a caller or
  chat name is no longer treated as a group when the payload has two members.
* **MQTT** — `hasConnected` follows broker disconnect and auto-reconnect.
* **Diagnostics** — logcat warns (tag `IsometrikFlutterCall`) when an incoming
  call cannot alert fully: notifications off, the incoming channel lowered,
  or full-screen intents not allowed (Android 14+).


## 1.0.0

### Upgrading from 0.0.1

Host apps written against 0.0.1 compile unchanged (checked by building the
0.0.1 example app and running its tests against this version). Behaviour to be
aware of:

* **Router** — new event `IsometrikRoutedVideoUpgradeCancelled` (the other
  person withdrew a video request). It is a subtype of
  `IsometrikRoutedIgnored`, so existing exhaustive `switch` statements still
  compile and treat it as ignored; to react to it, match it before
  `IsometrikRoutedIgnored()`.
* **Timer** — listeners added to `IsometrikCallController` still fire every
  second while connected. New: `callDuration` (`ValueListenable<Duration>`)
  for the timer text and `stateChanges` (no timer ticks) for heavy UIs; the
  SDK's own widgets use these, so the video grid no longer rebuilds every
  second. `connectedAt` and `formatDuration` are public.
* `IsometrikCallConfiguration.toNativeMap()` no longer contains `appSecret`,
  `userSecret`, `licenseKey`, `keysetId`, `accountId` or `projectId`; REST and
  MQTT run in Dart, the native layer never needed them.
* Platform interface: `endCurrentCall({callId, reason})`, and new
  `startCallTone` / `stopCallTone` / `startOngoingCallService` /
  `stopOngoingCallService`. Only custom `IsometrikFlutterCallPlatform`
  implementations (or mocks that `implements` it) need to add them.
* Group calls: one invitee declining no longer ends the caller's call; the
  caller sees "<name> declined" instead. A 1:1 call that had people added, or
  was joined from a list, counts as a group. 1:1 behaviour is unchanged.
* `IsometrikCallPageConfig.showEncryptionLabel` now defaults to `false`
  (the call is not end-to-end encrypted, so the label was misleading) and is
  deprecated together with `encryptionLabelText` and `showMeetingIdDebug`.
* `IsometrikCallConfiguration.videoCallOption` is deprecated: use
  `videoUpgradeMode` (`false` still maps to `disabled`).
* Android: the plugin now declares `INTERNET` and `ACCESS_NETWORK_STATE`.
  If the host declares `BLUETOOTH_CONNECT`, the SDK asks for it together with
  the microphone.
* Android: **Answer** on the incoming-call notification now opens the app's
  launcher Activity directly (`PendingIntent.getActivity`); Android 12+
  blocked the old broadcast-then-launch route. Nothing to change in the app.
* Android: `onShowIncomingCall` (until now iOS-only, for `usePushKit: false`)
  is also called on Android; if you pass it, Android calls get the in-app
  incoming screen. Hosts that pass it for iOS only should check that their
  callback works on Android too.
* The caller hears ringback as soon as the call is placed, not only once the
  other phone reports "Ringing".
* `IsometrikCallStrings.reconnecting` (new, has a default). New platform
  interface methods `answerIncomingCall` / `setInAppIncomingUi` have default
  implementations, so custom platform implementations keep compiling.
* iOS: the plugin's sources moved from `ios/Classes/` to
  `ios/isometrik_flutter_call/Sources/isometrik_flutter_call/` (the Swift
  Package Manager layout). CocoaPods apps: run `pod install` once.

### Calls

* **Ringback from the first second** — the caller hears ringback as soon as
  the call is placed (WhatsApp / Teams), also when the other phone is
  offline or slow to report "Ringing". Video calls ring back on the
  loudspeaker on Android too.
* **Android incoming screen** — with `onShowIncomingCall`, a ringing call
  shows `IsometrikIncomingCallPage` (WhatsApp style); Accept / Decline go
  through native, so the notification, ringtone, timer and other engines
  stay in step, and the notification stays silent while the app is in
  front. `androidShowCallOverLockScreen` (off by default) shows the call
  over the lock screen. Answering from the notification now also closes the
  in-app incoming screen (it stayed under the call page).
* **Connection health** — "Reconnecting…" while media reconnects after a
  network change (`isReconnecting`); the call ends when the media room is
  lost for good, and a 1:1 call ends when the other phone drops out and is
  not back within 30 s (it used to stay open with nobody on the other end).
* **Android: ringing when the app is closed** —
  `IsometrikCallSdk.handleIncomingCallPush(data)` rings for a high-priority
  FCM data message, in the background isolate of a killed app too: incoming
  notification with Answer / Decline, no-answer timeout, the caller's
  cancel push (`action: meetingEndedDueToNoUserPublishing`) stops it, and
  Decline / timeout reject on the server. The app owns Firebase; the SDK has
  no Firebase dependency (INTEGRATION §6.2). `meetingFromPushData` decodes
  the message.
* **Android: several Flutter engines** — the ringing call belongs to the
  process, not to one engine: a call rung by the FCM isolate is answered,
  declined and timed out from the app's UI (and the reverse), rings once
  when MQTT and FCM both deliver it, and survives the background engine
  going away. New native event `incomingCallClosed` (another engine ended the
  ringing call; the SDK handles it).
* **Swift Package Manager** — the iOS plugin builds with SwiftPM as well as
  CocoaPods (`Package.swift`, depends on flutter_webrtc's `WebRTC`). Turn it
  on per app with `flutter: config: enable-swift-package-manager: true`.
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
* `IsometrikCallSdk.registerGroupCall(meetingId)` — for custom call UIs: mark
  a call as a group once it grows (`IsometrikCallController` does this
  itself).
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
* **The call never loses its screen** — when the app opens another screen over
  a live call (e.g. the user taps a chat notification) or its navigation
  removes the call page (`pushAndRemoveUntil`, `pushReplacement`, go_router
  `go`), the call moves to the floating window; tap it to return.
  `IsometrikCallPageConfig.minimizeWhenHidden: false` turns this off.
* **Hold call** and a **More (⋯) menu** — the control bar's screen-share
  button is now a ⋯ button whose menu has *Hold call* and *Share screen*. On
  hold, mic, camera and screen share pause and remote audio stops; the others
  see "‹name› put you on hold". `IsometrikCallPageConfig.showHoldButton`;
  `IsometrikCallController.setHold` / `toggleHold` / `isOnHold` /
  `isParticipantOnHold`; new `IsometrikCallStrings` entries for the menu and
  hold texts.
* **Screen share keeps people visible** (as in Teams) — while someone
  presents, the shared screen is on stage with a strip of participant tiles
  under it (beside it in landscape): presenter first, you last, camera or
  avatar, mute badge and speaking border. A handle collapses the strip to give
  the screen the full area. New `IsometrikParticipantStrip` widget and
  `IsometrikCallStrings.showParticipants` / `hideParticipants`. Sharing from
  an audio call no longer switches the sharer to an empty video layout.
* Accessibility labels on every control; text scale capped so large fonts do
  not break the layout.
* `headerBuilder`, `statusTextStyle`, `peerNameTextStyle` and
  `showVideoUpgradeButton` are now honoured.

### Security & privacy

* Android: an Accept intent must carry the ringing call's random token, kept
  in app-private storage and inside the notification's immutable
  `PendingIntent`. The launcher Activity is exported, so without it any app
  on the phone could answer a call and open the microphone.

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

* Call waiting: when the call on hold ends on the server while another rings,
  only the held call ends; declining the ringing call afterwards no longer
  "returns" to the call that is over.
* A decline whose payload names only the caller is no longer read as the
  caller's own action: the caller now hears the busy tone and the meeting is
  closed server-side.
* Leave / reject are retried once after a network or server error; if they
  still fail, the next end (or the native end event) tries again instead of
  being skipped for two minutes.
* A failed accept now rejects the call, so the caller stops ringing.
* A create / accept that timed out but succeeded on the server is left
  automatically (`IsometrikHttpClient.sendJson(onLateSuccess:)`), so nobody
  keeps ringing for a call this device gave up on.
* A video request accepted after it was cancelled or timed out no longer
  turns the camera on.
* iOS: after a call cancelled before it connected, the audio session is
  released, so other apps' audio is no longer ducked.
* iOS: a waiting incoming call no longer changes the audio routing of the
  call in progress.
* Android: the ongoing-call and screen-share services start with
  `startService`, so a refused foreground start (Android 14 rules) can no
  longer crash the app; a running "Ongoing call" notification survives a
  failed refresh.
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

* Initial internal release.
