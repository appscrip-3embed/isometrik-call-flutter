# Integrating `isometrik_flutter_call`

Step-by-step guide to add this package to a Flutter app and wire calling, MQTT, and (on iOS) CallKit / PushKit.

---

## 1. Add the dependency

### From pub.dev (when published)

```yaml
# pubspec.yaml
dependencies:
  isometrik_flutter_call: ^1.0.0
```

### From a path (monorepo / local checkout)

```yaml
dependencies:
  isometrik_flutter_call:
    path: ../isometrik_flutter_call
```

Then:

```bash
flutter pub get
```

---

## 2. iOS capabilities (VoIP / CallKit)

In **Xcode** → your **Runner** target → **Signing & Capabilities**:

1. **+ Capability** → **Push Notifications**
2. **+ Capability** → **Background Modes** → enable:
   - **Voice over IP**
   - **Remote notifications**
   - **Audio, AirPlay, and Picture in Picture** (keeps the call audible when
     the app is in the background without CallKit, e.g. `usePushKit: false`)

Add **Privacy** strings in `ios/Runner/Info.plist` as needed, for example:

```xml
<key>NSMicrophoneUsageDescription</key>
<string>Needed for voice and video calls</string>
<key>NSCameraUsageDescription</key>
<string>Needed for video calls</string>
```

If you use `permission_handler` (the SDK does), also enable iOS permission
handlers in `ios/Podfile` `post_install`:

```ruby
target.build_configurations.each do |config|
  config.build_settings['GCC_PREPROCESSOR_DEFINITIONS'] ||= [
    '$(inherited)',
    'PERMISSION_CAMERA=1',
    'PERMISSION_MICROPHONE=1',
  ]
end
```

Then run `flutter clean && flutter pub get && cd ios && pod install`.

> **Android** has no CallKit/PushKit. Incoming calls arrive over MQTT and ring
> with a call notification (Answer / Decline, full-screen on the lock screen
> where Android allows it); a connected call runs an "Ongoing call"
> microphone foreground service. See §7.7.

---

## 3. Minimal Dart bootstrap

Create a single long-lived **`IsometrikCallSdk`** instance (e.g. register in `GetIt`, `Provider`, or a top-level `app_sdk.dart`).

```dart
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';

final IsometrikCallSdk callSdk = IsometrikCallSdk();

Future<void> initCallingSdk() async {
  await callSdk.initialize(
    const IsometrikCallConfiguration(
      accountId: 'YOUR_ACCOUNT_ID',
      projectId: 'YOUR_PROJECT_ID',
      keysetId: 'YOUR_KEYSET_ID',
      licenseKey: 'YOUR_LICENSE_KEY',
      appSecret: 'YOUR_APP_SECRET',
      userSecret: 'YOUR_USER_SECRET',
    ),
  );
}
```

After your user logs in and you have **user id** + **user token** (same as Swift `UserDefaults` / `IsometrikCall`):

```dart
await callSdk.updateUserSession(
  userId: userId,
  userToken: userToken,
);

await callSdk.registerForVoipPushes(); // iOS PushKit; safe no-op elsewhere
await callSdk.connectMqtt();
```

---

## 4. Meeting router (MQTT → typed events)

This mirrors Swift **`MQTT+ISMCall.swift`**: raw MQTT JSON becomes **`IsometrikRoutedMeetingEvent`** instances so your UI can react without re-implementing the `switch`.

### 4.1 Attach the router

After MQTT is connected:

```dart
callSdk.attachMeetingRouterToMqtt();

callSdk.meetingRouter.events.listen((event) async {
  switch (event) {
    case IsometrikRoutedMeetingCreated(:final meeting):
      // Swift: callDetails = meeting
      break;
    case IsometrikRoutedMeetingEnded(:final meeting):
      // Disconnect LiveKit UI + end native call. Pass the meeting id: during
      // call waiting the ended call may not be the one ringing.
      await callSdk.endNativeCall(
        reason: IsometrikNativeEndReason.remoteEnded,
        meetingId: meeting.meetingId,
      );
      break;
    case IsometrikRoutedMemberLeftOrRejected(:final meeting):
      // 1:1 only: in a group call one person leaving / declining is not the end.
      await callSdk.endNativeCall(
        reason: IsometrikNativeEndReason.remoteEnded,
        meetingId: meeting.meetingId,
      );
      break;
    case IsometrikRoutedRemotePublishingStarted():
      await callSdk.markOutgoingConnected();
      break;
    case IsometrikRoutedLocalSessionSuperseded(:final meeting):
      await callSdk.endNativeCall(
        reason: IsometrikNativeEndReason.answeredElsewhere,
        meetingId: meeting.meetingId,
      );
      break;
    case IsometrikRoutedCallRinging():
      // Update UI: ringing
      break;
    case IsometrikRoutedVideoUpgradeRequest(:final meeting):
      // Show “upgrade to video?” dialog
      break;
    case IsometrikRoutedVideoUpgradeRejected():
    case IsometrikRoutedVideoUpgradeAccepted():
    case IsometrikRoutedVideoUpgradeCancelled():
      // IsometrikCallController handles all of these for IsometrikCallPage.
      break;
    case IsometrikRoutedIgnored(:final reason):
      // Optional: debug log — `reason`
      break;
  }
});
```

`IsometrikRoutedVideoUpgradeCancelled` is a subtype of
`IsometrikRoutedIgnored`, so switches written before it existed still compile
(it lands in the `Ignored` case). To handle it, put its case **before**
`IsometrikRoutedIgnored()`.

> Use `unawaited(...)` from `dart:async` if your linter forbids unawaited futures on `listen`.

### 4.2 Keep `meetingRouterContext` in sync

The router compares MQTT payloads to **your** current call state. Update these from your in-call screen (see also **`IsometrikMeetingRouterContext`** dartdoc):

| Field | When to set | Swift analogue |
|--------|-------------|----------------|
| `currentUserId` | After login | Set automatically by `updateUserSession` on the SDK |
| `uiMeetingId` | When call UI opens for a meeting | `ISMLiveCallView.shared.meetingId` |
| `callDetailsMeetingId` | Often set by SDK on outgoing/incoming; override if needed | `callDetails?.meetingId` |
| `outgoingCallPending` | Set `true` during outgoing ring; SDK sets after `createOutgoingCall` | `outgoingCallID != nil` |
| `nativeCallActive` | `true` while CallKit considers you in a call | Active `callIDs` |
| `callAnsweredByDeviceId` | Your device id when **this** device answers | `callAnsweredByDeviceId` |

Example when your call page opens:

```dart
callSdk.meetingRouterContext.uiMeetingId = activeMeetingId;
```

When this device answers (use the same stable id you use server-side, e.g. from `device_info_plus` / your own id):

```dart
callSdk.meetingRouterContext.callAnsweredByDeviceId = myDeviceIdString;
```

On teardown:

```dart
callSdk.endNativeCall(); // also clears most router fields via SDK
```

### 4.3 Detach on logout / dispose

```dart
callSdk.detachMeetingRouter();
// or full logout:
await callSdk.logout();
```

---

## 5. REST + outgoing call (full flow)

```dart
final result = await callSdk.createOutgoingCall(
  memberId: remoteMemberId,
  displayUser: IsometrikCallDisplayUser(
    userId: remoteMemberId,
    userName: remoteDisplayName,
  ),
  callType: IsometrikLiveCallType.videoCall,
);

switch (result) {
  case IsometrikSuccess(:final data):
    final token = data.rtcToken!;
    final url = callSdk.configuration!.streamingUrl;
    // Connect LiveKit with IsometrikLiveKitSessionManager
    break;
  case IsometrikFailure(:final error):
    break;
}
```

---

## 6. VoIP push → incoming call

Listen to native events:

```dart
callSdk.native.events.listen((e) {
  if (e.type == 'incomingVoipPush') {
    final raw = e.payload['payload'];
    if (raw is Map) {
      final meeting = IsometrikCallSdk.meetingFromVoipPayload(
        Map<String, dynamic>.from(raw),
      );
      if (meeting != null) {
        unawaited(callSdk.reportIncomingCallFromMeeting(meeting));
      }
    }
  }
});
```

### 6.1 Background / terminated / locked device (watchdog safety)

If incoming VoIP works in the foreground but you see `EXC_CRASH (SIGKILL)` with **`Termination Reason: FRONTBOARD 0xBAADCA11`** on a cold launch, that is typically iOS killing the process for **watchdog / lifecycle deadlines**, not a Dart exception.

**Native guarantees (PushKit)**

- Every VoIP push schedules handling on the **main queue** (CallKit requirement), even if the delegate callback arrives off the main thread.
- PushKit’s **`completion` handler is invoked exactly once** per push: normally right after CallKit’s `reportNewIncomingCall` completion; if that callback never runs (should be rare), an emergency fallback fires after several seconds so iOS never waits indefinitely.
- **`completion` is never delayed behind Flutter** — the plugin calls PushKit completion before sending `incomingVoipPush` on the EventChannel (cold start can delay the channel; that must not block PushKit).
- **Missing payload fields** still produce a valid CallKit report: display name falls back to `"Incoming Call"`; if no `callId` / `call_id` / `meetingId` is present, a **new UUID** is used so reporting always completes.

**Host app expectations**

- Call `initialize`, then `updateUserSession`, then `registerForVoipPushes()` as early as your product allows after login (same order as this doc).
- Avoid blocking the main thread during app startup when a VoIP push can wake the app (heavy sync I/O, large JSON parsing on the main isolate, etc.).
- In **Xcode → Devices**, inspect console lines prefixed with **`[ISMCall]`**: `VoIP push handling …`, `reportNewIncomingCall finished …`, `VoIP PushKit completion() after …s`. If you see **`VoIP PushKit completion FALLBACK`**, CallKit did not finish within the safety window — investigate CallKit errors or main-thread contention.

### 6.2 Android: ringing when the app is closed (FCM)

Over MQTT, Android rings only while the app runs. To ring when it is in the
background or killed, as WhatsApp does, send the call as a high-priority
**Firebase Cloud Messaging data message** and pass it to the SDK.

**What the SDK does:** `handleIncomingCallPush(data)` plays the ringtone and
shows the incoming-call notification (Answer / Decline; full screen on the
lock screen). Answer opens the app, and the call continues like any other
incoming call: `enableAutoCallHandling`'s `onShowCallPage` gets the
controller. Decline, the no-answer timeout and the caller hanging up stop the
ringing and tell the server. If the app's UI is running too, it takes the call
over, and a call delivered by both MQTT and FCM rings once.

**What your app does:** the Firebase project, `google-services.json`,
`firebase_core` / `firebase_messaging`, registering the FCM token with the
server that sends the push, and the code below. The SDK has no Firebase
dependency.

```dart
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';

/// Runs in a separate isolate when the app is in the background or killed:
/// nothing from main() ran here.
@pragma('vm:entry-point')
Future<void> onBackgroundPush(RemoteMessage message) async {
  final sdk = IsometrikCallSdk();
  // Optional but recommended: with a session, the caller sees "Ringing"
  // and Decline reaches the server at once (else at the next app start).
  final user = await loadSignedInUser(); // your own storage
  if (user != null) {
    await sdk.initialize(myCallConfiguration);
    await sdk.updateUserSession(userId: user.id, userToken: user.token);
    sdk.meetingRouterContext.currentUserId = user.id;
  }
  // Returns once the phone rings. Keep this handler short: firebase_messaging
  // runs background messages one at a time.
  await sdk.handleIncomingCallPush(message.data);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp();
  FirebaseMessaging.onBackgroundMessage(onBackgroundPush);
  // App in the foreground: MQTT usually delivered the call already; the SDK
  // rings once either way.
  FirebaseMessaging.onMessage.listen(
    (m) => IsometrikCallSdk().handleIncomingCallPush(m.data),
  );
  runApp(const MyApp());
}
```

At app start, restore the signed-in session (`initialize`,
`updateUserSession`) and then call `enableAutoCallHandling`, before or soon
after the first frame: Answer from the notification can be what started the
app, and the SDK accepts that call with this session once auto handling is
on.

`handleIncomingCallPush` returns `false` for a message that is not a call (so
you can handle your other pushes) and on iOS, where calls come through
PushKit (§6).

**The push** (from your server, or Isometrik if it sends FCM for you):

- A **data** message, no `notification` block: Android shows notification
  messages itself and never runs the handler for them in the background.
- `android.priority: "high"`, and a short `ttl` (about the no-answer time,
  60 s by default) so a phone that was offline does not ring for an old call.
- The meeting fields the iOS VoIP push and the MQTT event carry: `meetingId`
  (or `callId`), `createdBy`, `initiatorName` (shown as the caller),
  `customType` (`AudioCall` / `VideoCall`) or `audioOnly`, `members`. Values
  can be strings or JSON strings (FCM data values are strings), flat or under
  one `payload` / `data` / `meeting` key.
- **When the caller cancels**, send the same push with
  `"action": "meetingEndedDueToNoUserPublishing"`. A closed app has no MQTT,
  so without it the phone rings until the no-answer time.

```json
{
  "message": {
    "token": "<device FCM token>",
    "android": { "priority": "high", "ttl": "60s" },
    "data": {
      "meetingId": "6745…",
      "createdBy": "<caller user id>",
      "initiatorName": "Alice",
      "customType": "AudioCall",
      "members": "[{\"memberId\":\"…\",\"memberName\":\"Alice\"}]"
    }
  }
}
```

**Also:**

- Ask for the notification permission (Android 13+) when the user signs in:
  a killed app has no screen to ask from, and without it the call cannot
  ring. Android 14+: see `USE_FULL_SCREEN_INTENT` in §7.7.
- The ringtone plays from your app's process. Android may freeze or end a
  background process; Answer, Decline and the cancel push wake it, so send
  the cancel push.
- Test on a real device with the app swiped away, and with the screen
  locked. A **force-stopped** app (Settings → Force stop) gets no pushes
  until the user opens it again; that is Android's rule. Some manufacturers
  also stop background apps (docs/PRODUCTION_CHECKLIST.md §4).

### 6.3 Android: incoming call screen and lock screen

Pass `onShowIncomingCall` to `enableAutoCallHandling` and a ringing call gets
the full incoming screen (caller, photo, Accept / Decline), as in WhatsApp:

```dart
sdk.enableAutoCallHandling(
  onShowCallPage: (c) => IsometrikCallPage.show(context, controller: c),
  onShowIncomingCall: (call) =>
      IsometrikIncomingCallPage.show(context, sdk: sdk, call: call),
);
```

- The page closes itself when the call is answered (here or from the
  notification), declined, cancelled by the caller or times out.
- While the app is in front, the incoming notification is posted silently, so
  no heads-up covers the page. In the background it rings as before.
- Without `onShowIncomingCall`, Android calls ring as a notification only.

**Lock screen.** By default a call on a locked phone rings as a notification,
and Accept asks the user to unlock. `androidShowCallOverLockScreen: true`
shows the app over the lock screen while a call rings or is live (no unlock
needed, as in WhatsApp) and resets this when it ends. Turn it on only if the
call page stays on top while the phone is locked: a Flutter app is usually
one Activity, so leaving or minimizing the call page would show the rest of
your app without unlocking.

---

## 7. Login API (optional)

```dart
final auth = await callSdk.login(email: email, password: password);
```

---

## 7.0 iOS without CallKit (`usePushKit: false`)

There is no system incoming screen in this mode, so pass `onShowIncomingCall`
and show the SDK's ringing page (the same callback drives Android's incoming
screen, §6.3):

```dart
sdk.enableAutoCallHandling(
  onShowCallPage: (c) => IsometrikCallPage.show(context, controller: c),
  onShowIncomingCall: (call) =>
      IsometrikIncomingCallPage.show(context, sdk: sdk, call: call),
);
```

Accept runs the same flow as a CallKit answer and ends in `onShowCallPage`.
Decline and the no-answer timeout reject the call. Calls only arrive over MQTT
while the app is running; a backgrounded or killed app won't ring.

---

## 7.1 Screen sharing (audio + video calls)

`IsometrikCallPage` offers **Share screen** in the More (⋯) menu of the control
bar, usable once the call is connected
(hide it with `IsometrikCallPageConfig(showScreenShareButton: false)`).
Custom UIs call `controller.toggleScreenShare()` / `setScreenShareEnabled(bool)`;
both return a short message when the request fails (e.g. consent denied), else `null`.
Remote shares appear full screen for everyone, including in audio-only calls.

**Android** — nothing to add. The plugin manifest declares
`FOREGROUND_SERVICE_MEDIA_PROJECTION` and a `mediaProjection` foreground service,
which Android 14+ requires before capture starts. The SDK asks for consent,
starts the service, then publishes; the service stops when sharing or the call ends.

**iOS** — ReplayKit needs a **Broadcast Upload Extension** in the host app
(LiveKit / flutter_webrtc template):

1. Add the extension target (e.g. `LiveKit Broadcast Extension`) with the
   `SampleHandler` / `SocketConnection` / `SampleUploader` sources.
2. Put the app and the extension in the same **App Group**.
3. Runner `Info.plist`:
   ```xml
   <key>RTCAppGroupIdentifier</key>
   <string>group.your.app.group</string>
   <key>RTCScreenSharingExtension</key>
   <string>your.bundle.id.BroadcastExtension</string>
   ```

4. *(Recommended)* In the extension's `SampleHandler`, observe the Darwin
   notification `iOS_BroadcastRequestStop` (posted by LiveKit's
   `BroadcastManager().requestStop()`) and call `finishBroadcastWithError`.
   The SDK then stops the broadcast from the Stop button and when the call
   ends. Without it, Stop falls back to the system picker, and a broadcast left
   running after the call ends only stops when the user taps the red status bar.

Tapping share opens the system broadcast picker; LiveKit publishes once it starts.

## 7.1.1 Hold call

The More (⋯) menu also has **Hold call** once the call is connected (hide it
with `IsometrikCallPageConfig(showHoldButton: false)`; with neither entry the
⋯ button is not shown). On hold this user's microphone, camera and screen share
pause and they hear nobody; the call page shows "Call on hold" with a
**Resume** button. Resuming restores mute, camera and the screen share as they
were. The others see "‹name› put you on hold" (1:1) or an "On hold" label on
that person's tile (group).

Custom UIs: `controller.isOnHold`, `canHold`, `setHold(bool)`, `toggleHold()`,
`isRemoteOnHold`, `isParticipantOnHold(identity)`. While on hold, hide remote
video yourself (the SDK pauses remote audio only; LiveKit's adaptive stream
pauses video that is not on screen).

Hold is signalled over a LiveKit data message (topic
`IsometrikCallController.holdDataTopic`), so the other side needs this SDK
version to show the hold banner; older apps just hear silence. Hold is
in-app only: CallKit / the Android notification still show the call as active.

## 7.2 Audio output (speaker / AirPods / headset)

With only the phone's speaker and earpiece available, the audio button toggles
the speaker. When AirPods, another Bluetooth headset, wired headphones or car
audio is connected, the button shows that device's icon and opens a WhatsApp-style
picker (Speaker, AirPods, …). The earpiece is listed on audio calls only. Turn
the picker off with `IsometrikCallPageConfig(showAudioRoutePicker: false)`.

Custom UIs: `controller.audioRoutes`, `selectedAudioRoute`,
`hasExternalAudioDevice`, `selectAudioRoute(route)`, `refreshAudioRoutes()`.
Routes update live as devices connect or disconnect.

**Android** — Bluetooth headsets on Android 12+ need `BLUETOOTH_CONNECT`.
Declare it in the host manifest; the SDK then asks for it together with the
microphone (a denial never blocks the call). Without it only the speaker,
earpiece and wired headsets are offered.

## 7.3 Adding people to a call

Adding people is **off by default**. Turn it on per app with
`IsometrikCallPageConfig(allowAddParticipants: true)`.

When on, the top-right button opens **Add people** on a 1:1 call, and the
**participants sheet** on a group call (connected / not connected) gets an
"Add people" row. Once people are added, a 1:1 call switches to the group
layout and the header reads "Asha & Ravi". When off, 1:1 calls have no
top-right button and group calls still show the participants sheet, view only.

| Endpoint | SDK | Controller |
| --- | --- | --- |
| `GET /meetings/v1/members?meetingId=` | `sdk.fetchMeetingMembers` | `fetchMeetingMembers()` → `meetingMembers` |
| `GET /meetings/v1/eligible/members?meetingId=&searchTag=&skip=&limit=` | `sdk.fetchEligibleMeetingMembers` | `fetchEligibleMembers()` |
| `PUT /meetings/v1/members` `{members, meetingId}` | `sdk.addMeetingMembers` | `addMembers(people)` |

`controller.isMultiParty` is true for group calls, after people are added, or
when more than one remote participant is in the room.

---

## 7.4 Turning on video in an audio call

`IsometrikCallConfiguration.videoUpgradeMode` decides what the camera button
does on an audio call:

| Mode | 1:1 audio call | Group call |
| --- | --- | --- |
| `requestApproval` (default) | Sends a request; the other person sees "<name> wants to switch to video" with **Not now / Switch**. You see "Asking to switch to video…" with **Cancel**; no answer in 30 s cancels it. Both asking at once switches straight away. | Camera turns on |
| `direct` | Camera turns on; the other side just sees your video (Teams / Meet) | Camera turns on |
| `disabled` | No camera button on audio calls | No camera button |

Once either side has video, the camera button simply turns your camera on and
off. Video switches the audio to the loudspeaker unless a headset or
Bluetooth device is in use. Custom UIs: `controller.toggleCamera()`,
`canToggleCamera`, `isVideoUpgradePending`, `cancelVideoUpgradeRequest()`,
`videoUpgradeRequestTimeout`.

Mixed calls work as expected: people with their camera off show an avatar
tile with their name, people with video show video, in the same grid.

## 7.5 Theme, fonts and text

```dart
IsometrikCallPage(
  controller: controller,
  config: IsometrikCallPageConfig(
    // Start from your app's colours, or set any field of IsometrikCallTheme.
    theme: IsometrikCallTheme.fromColorScheme(
      Theme.of(context).colorScheme,
      fontFamily: 'Inter',
    ).copyWith(tileRadius: 20, controlButtonSize: 60),
    strings: IsometrikCallStrings(
      calling: 'Appel…',
      videoUpgradeRequest: (name) => '$name veut passer en vidéo',
    ),
  ),
);
```

Pass the same `theme` / `strings` to `IsometrikIncomingCallPage.show`.
Widgets you return from `headerBuilder` and other builders can read them with
`IsometrikCallThemeScope.of(context)` / `.stringsOf(context)`. Text on the call
screens stops growing at `theme.maxTextScale` (default 1.3×) so large
accessibility fonts never push controls off screen.

Android notification text (incoming call, ongoing call, screen sharing,
channel names) comes from `IsometrikCallConfiguration.nativeStrings`.

## 7.6 Group call layout

| People (incl. you) | Portrait | Landscape |
| --- | --- | --- |
| 2 | stacked halves | side by side |
| 3 | 1 on top, 2 below | 3 across |
| 4 | 2 × 2 | 2 × 2 |
| 5–8 | short row on top, then rows of 2 | rows of 3–4 |
| 9+ | scrolling, 2 columns; your tile floats bottom-right | 4 columns |

Each tile shows the name, a muted badge and a border while that person
speaks. Use `IsometrikParticipantGrid` / `IsometrikGridLayout` in your own UI
for the same behaviour.

## 7.7 Sounds, background and Android notifications

- **Sounds** — ringback from the moment the call is placed until it is
  answered (also while the other phone is still being reached, as in
  WhatsApp / Teams; on the loudspeaker for video calls), a busy tone when they
  decline, a short tone when they hang up. Turn any off with
  `callSounds: IsometrikCallSounds(busy: false)` or all with
  `IsometrikCallSounds.none()`. The incoming ringtone is the system one (iOS
  CallKit, Android `androidIncomingRingtoneUri` or the default ringtone).
- **Network** — when the connection drops, the call screen shows
  "Reconnecting…" (`IsometrikCallStrings.reconnecting`,
  `IsometrikCallController.isReconnecting`) while media reconnects. If it
  cannot, the call ends. On a 1:1 call, if the other phone drops out (crash,
  no network, battery) and is not back within 30 s, the call ends too.
- **Background** — the camera pauses when the app goes to the background and
  resumes when it returns; audio continues. Android keeps the microphone
  alive with an "Ongoing call" foreground service whose notification has a
  **Hang up** button (`androidOngoingCallNotification: false` to manage this
  yourself).
- **Android permissions** — the plugin declares `INTERNET`,
  `ACCESS_NETWORK_STATE`, `POST_NOTIFICATIONS`, `USE_FULL_SCREEN_INTENT`,
  `FOREGROUND_SERVICE_MICROPHONE`, `FOREGROUND_SERVICE_MEDIA_PROJECTION`,
  `MODIFY_AUDIO_SETTINGS` and `VIBRATE`. Add `BLUETOOTH_CONNECT` for Bluetooth
  headsets on Android 12+.
  On Android 14+, Google Play keeps `USE_FULL_SCREEN_INTENT` granted only for
  apps whose core feature is calling; if `NotificationManager.canUseFullScreenIntent()`
  is false, the call rings as a heads-up notification — offer a shortcut to
  the "Full-screen notifications" setting.

## 7.8 Call log

```dart
IsometrikCallSdk.instance.callLog.listen((IsometrikCallLogEntry e) {
  // e.direction  (outgoing / incoming)
  // e.endReason  (completed, cancelled, declined, noAnswer, missed,
  //               answeredElsewhere, failed)
  // e.startedAt, e.connectedAt, e.endedAt, e.duration
  // e.isVideo, e.isGroup, e.peerName, e.peerImageUrl
  saveToHistory(e.toJson());
});
```

One entry per call, including missed calls that rang while the app was in the
background (as long as the app process was alive). The SDK does not store
entries. On iOS the same calls show in the Phone app's Recents
(`includeCallsInRecents`, default on).

## 7.9 Logging and security

```dart
IsometrikLog.level = IsometrikLogLevel.info; // debug builds default to debug
IsometrikLog.sink = (level, tag, message, {error, stackTrace}) {
  crashReporter.log('[$tag] $message');
};
```

Tokens, secrets and license keys are redacted before a line reaches the sink.
Release builds log warnings and errors only.

- Turn on `mqttUseTls` (with the TLS port of your MQTT broker): the broker
  credentials are sent when connecting.
- `appSecret`, `userSecret` and `licenseKey` ship inside the app. Keep them
  out of source control and rotate them in the Isometrik dashboard if they
  leak.

---

## 8. Checklist

- [ ] `initialize` + `updateUserSession` before REST/MQTT that need user token  
- [ ] iOS capabilities + plist usage strings  
- [ ] `registerForVoipPushes` on iOS  
- [ ] Android: FCM data push → `handleIncomingCallPush`, plus the end push (§6.2)  
- [ ] Android: `onShowIncomingCall` for the incoming screen; decide on `androidShowCallOverLockScreen` (§6.3)  
- [ ] `connectMqtt` after session ready  
- [ ] `attachMeetingRouterToMqtt` + listen to `meetingRouter.events`  
- [ ] Set `uiMeetingId` / `callAnsweredByDeviceId` from your call UI  
- [ ] `logout` or `detachMeetingRouter` when signing out  
- [ ] iOS screen share: Broadcast Upload Extension + App Group + `RTC*` plist keys (§7.1)  
- [ ] Choose `videoUpgradeMode` (§7.4) and pass your `theme` / `strings` (§7.5)  
- [ ] Android: `BLUETOOTH_CONNECT` in the app manifest (§7.7)  
- [ ] Store `callLog` entries if you show a call history (§7.8)  
- [ ] `mqttUseTls: true` and credentials kept out of git (§7.9)  

For layer details, see **[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)**.
Before release, go through **[docs/PRODUCTION_CHECKLIST.md](docs/PRODUCTION_CHECKLIST.md)**.
