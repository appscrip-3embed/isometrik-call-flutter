# isometrik_flutter_call

Production-style Flutter calling SDK aligned with the iOS `LiveKitCall` / `ISMSwiftCall` modules:

| Concern | Swift reference | Dart |
|--------|-----------------|------|
| Config | `ISMCallConfiguration` | `IsometrikCallConfiguration` |
| REST meetings | `ISMCallMeetingViewModel` | `IsometrikMeetingRepository` |
| Auth / search | `authenticate`, `fetchUsers` | `IsometrikAuthRepository` |
| MQTT | `ISMMQTTManager` | `IsometrikMqttService` |
| CallKit / PushKit | `ISMCallManager` | `IsometrikFlutterCall` (native) |
| Facade | `IsometrikCall` app wiring | **`IsometrikCallSdk`** |

See **[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)** for layer diagram and extension points.

**Integration steps for host apps:** **[INTEGRATION.md](INTEGRATION.md)**.

**Before going live:** **[docs/PRODUCTION_CHECKLIST.md](docs/PRODUCTION_CHECKLIST.md)**
(credentials, TLS, store declarations, known limitations, device test matrix).

## Features

- **1:1 and group calls** (audio and video) with a ready-made call screen
  (`IsometrikCallPage`) and incoming screen (`IsometrikIncomingCallPage`).
- **Group grid** for 2–8 people without scrolling, scrolling from 9, portrait
  and landscape (`IsometrikParticipantGrid`).
- **Audio → video** the WhatsApp way (the other person approves) or the
  Teams way (camera just turns on): `videoUpgradeMode`.
- **Theme and strings** for every colour, font, radius and label
  (`IsometrikCallTheme`, `IsometrikCallStrings`).
- **Call sounds**: ringback from the moment the call is placed, busy, call
  ended (`IsometrikCallSounds`).
- **Connection health**: "Reconnecting…" on network changes; calls end
  cleanly when media is lost or the other phone drops out.
- **Call log** stream of finished calls, with missed / declined / answered
  elsewhere (`IsometrikCallSdk.callLog`); iOS calls also appear in Recents.
- **iOS CallKit + PushKit**: incoming / outgoing, call waiting, mute, speaker,
  no-answer hang-up, audio routes (AirPods, car, …), screen share.
- **Android**: in-app incoming screen (`onShowIncomingCall`), incoming call
  notification with full-screen intent, optional lock-screen calls, ringing
  when the app is closed from your FCM data push (`handleIncomingCallPush`),
  ongoing call notification with Hang up (keeps the mic alive in the
  background), audio routes, screen share.
- **iOS Swift Package Manager** and CocoaPods.
- **REST + MQTT** — same endpoints, headers and topics as the Swift SDK.
- **Logging** through `IsometrikLog`, with tokens and secrets redacted.

## Recommended usage (`IsometrikCallSdk`)

```dart
final sdk = IsometrikCallSdk.instance;

await sdk.initialize(const IsometrikCallConfiguration(
  accountId: '…',
  projectId: '…',
  keysetId: '…',
  licenseKey: '…',
  appSecret: '…',
  userSecret: '…',
  videoUpgradeMode: IsometrikVideoUpgradeMode.requestApproval, // or .direct
  mqttUseTls: true, // with your cluster's TLS MQTT port
));

// After login (or use sdk.login(email:, password:))
await sdk.updateUserSession(userId: userId, userToken: userToken);
await sdk.registerForVoipPushes();
await sdk.connectMqtt();
sdk.attachMeetingRouterToMqtt();

// Incoming calls: show the SDK call page when one is answered.
sdk.enableAutoCallHandling(
  onShowCallPage: (controller) => navigator.push(MaterialPageRoute(
    builder: (_) => IsometrikCallPage(controller: controller),
  )),
);

// Outgoing 1:1, group, or join a running meeting.
final call = await sdk.startCall(
  memberId: calleeId,
  memberName: 'Jane',
  callType: IsometrikLiveCallType.audioCall,
);
final group = await sdk.startGroupCall(
  memberIds: <String>[a, b, c],
  groupName: 'Design team',
);
final joined = await sdk.joinCall(meetingId: meetingId);

// Your look and language.
IsometrikCallPage(
  controller: call!,
  config: IsometrikCallPageConfig(
    theme: IsometrikCallTheme.fromColorScheme(Theme.of(context).colorScheme),
    strings: const IsometrikCallStrings(calling: 'Appel…'),
  ),
);

// Call history.
sdk.callLog.listen((entry) => history.add(entry));
```

See **[INTEGRATION.md](INTEGRATION.md)** for platform setup (capabilities,
permissions, background modes) and every option.

## Direct repository access (advanced)

Use when you do not want the facade:

```dart
final client = IsometrikHttpClient(
  baseUrl: 'https://apis.isometrik.io',
  meetingHeaders: () => { 'appSecret': '…', 'userToken': token, 'licenseKey': '…' },
  authHeaders: () => { 'appSecret': '…', 'userSecret': '…', 'licenseKey': '…' },
);
final repo = IsometrikMeetingRepository(client);
```

## iOS host app setup

- Capabilities: **Push Notifications**, **Background Modes** (Voice over IP,
  Remote notifications, Audio).
- `Info.plist`: microphone / camera usage strings for video calls.
- `Podfile` (`post_install`): add `PERMISSION_CAMERA=1` and `PERMISSION_MICROPHONE=1`
  in `GCC_PREPROCESSOR_DEFINITIONS` for `permission_handler`.

## LiveKit

```dart
final session = IsometrikLiveKitSessionManager();
await session.connect(url: 'wss://…', token: rtcToken);
await session.disconnect();
```

## Example

```bash
cd example && flutter run
```

## Android host app setup

The plugin manifest declares network, notifications, full-screen intent,
foreground service (microphone, media projection) and audio-settings
permissions. Add `android.permission.BLUETOOTH_CONNECT` to your app for
Bluetooth headsets on Android 12+: the SDK then asks for it together with the
microphone on call start (a denial never blocks the call). The SDK also asks
for `RECORD_AUDIO` / `CAMERA` on call start.

Incoming calls reach a closed app only through an FCM data message that your
app passes to `IsometrikCallSdk.handleIncomingCallPush`; the Firebase setup is
your app's (INTEGRATION §6.2).

## Security

- `appSecret`, `userSecret` and `licenseKey` live in the app binary. Treat
  them as shippable-but-revocable keys: keep them out of git (`.env` is
  ignored), rotate them in the Isometrik dashboard if they leak, and prefer
  fetching them from your backend after login.
- Turn on `mqttUseTls`: the broker credentials travel in the MQTT CONNECT
  packet.
- Never enable `apiDebugLogIncludeSecrets` outside a developer machine (it is
  ignored in release builds).

## pub.dev checklist

- Confirm `homepage` in `pubspec.yaml` (`repository` / `issue_tracker` point at the GitHub repo).
- Add changelog and API docs for each release.
