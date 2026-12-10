# Isometrik Flutter Call — architecture

This package mirrors the iOS `LiveKitCall` / `ISMSwiftCall` layering. Use this document when extending APIs so new code stays consistent.

## Layers

| Layer | Dart location | Responsibility |
|-------|----------------|----------------|
| **Configuration** | `lib/src/configuration/` | Static keys, URLs, MQTT host/port (Swift `ISMCallConfiguration`). |
| **Domain models** | `lib/src/models/` | Codable REST/MQTT payloads (`ISMMeeting`, `ISMCallMember`, enums). |
| **API (HTTP)** | `lib/src/api/` | `IsometrikHttpClient`, endpoints, `IsometrikResult` / errors (Swift `ISMCallAPIManager`). |
| **Repositories** | `lib/src/repositories/` | One class per remote area: meetings, auth (Swift `ISMCallMeetingViewModel`). |
| **Services** | `lib/src/services/` | Device id, session, PushKit token store, MQTT client (Swift `ISMMQTTManager`). |
| **SDK facade** | `lib/src/sdk/isometrik_call_sdk.dart` | Orchestrates REST + MQTT + native bridge + token sync (app entry point). |
| **Meeting router** | `lib/src/router/isometrik_meeting_router.dart` | MQTT → typed events (Swift `MQTT+ISMCall.handleTheMeetingEvents`). |
| **Native bridge** | `lib/src/platform/isometrik_flutter_call_facade.dart` | CallKit / PushKit only (Swift `ISMCallManager` UI-adjacent parts). |
| **LiveKit helper** | `lib/src/livekit_session_manager.dart` | Room connect/disconnect (Swift `ISMLiveCallView` LiveKit portion). |
| **Call UI** | `lib/src/ui/` | `IsometrikCallController` (call state, `ChangeNotifier`), `IsometrikCallPage` (view), `IsometrikIncomingCallPage`, `IsometrikParticipantGrid`, sheets, `IsometrikCallTheme` / `IsometrikCallStrings` / `IsometrikCallThemeScope`. |
| **Utilities** | `lib/src/utils/` | `IsometrikLog` — levels, pluggable sink, redaction. |

## Meeting router

- **`IsometrikMeetingRouterContext`** — host app mirrors Swift globals (`callDetails`, `outgoingCallID`, `meetingId` on UI, etc.).
- **`IsometrikMeetingRouter.route(IsometrikMeeting)`** — pure logic for tests.
- **`bind(IsometrikMqttService)`** — subscribe to `meetingEvents` and push to **`events`** stream.
- **`IsometrikCallSdk.attachMeetingRouterToMqtt()`** — one-line wiring after `connectMqtt()`.

See **[INTEGRATION.md](../INTEGRATION.md)** for field-by-field setup.

## Call UI

- **Controller / view split.** `IsometrikCallController` owns call state
  (status, media, video upgrade, end reason, notices, tones, background
  behaviour); `IsometrikCallPage` only renders it. A host can build its own UI
  on the controller.
- **Theme and strings** flow down through `IsometrikCallThemeScope`; widgets
  never hard-code colours or text. New UI must read
  `IsometrikCallThemeScope.of(context)` / `.stringsOf(context)`.
- **Timer** — `callDuration` is a `ValueListenable`, so only the timer text
  rebuilds each second.
- **Grid** — `IsometrikGridLayout.compute` is pure (unit-tested);
  `IsometrikParticipantGrid` lays tiles out from it.

## Call lifecycle and end reasons

- Every call ends once. The SDK remembers meetings the server or another
  device ended (`isMeetingTerminated`, two-minute TTL) so the native
  `callEnded` echo does not leave / reject a second time.
- Leave / reject retry once after a network or 5xx error; if they still fail
  the meeting is forgotten again, so the next end retries. A create / accept
  that timed out but succeeded later is left (`onLateSuccess`).
- Decline vs. leave: `isLocalMemberEvent` (internal) reads the actor of a
  decline from `userId` / `senderId` only — `createdBy` is the caller.
- Group calls are remembered by meeting id (`registerGroupCall`): created,
  rung or accepted as a group, or grown from 1:1 in the controller.
- `IsometrikNativeEndReason` (`local`, `remoteEnded`, `unanswered`,
  `answeredElsewhere`, `declinedElsewhere`, `failed`) travels to native code:
  iOS reports it to CallKit (Recents), Android echoes it in `callEnded`.
- The controller decides the user-facing `IsometrikCallEndReason` and emits
  one `IsometrikCallLogEntry`; the SDK logs incoming calls that never reached
  a call screen (missed, declined, answered elsewhere).
- Call waiting: native ends target a `callId`; ending one call never touches
  the other. Server-side ends (MQTT) target the meeting they name, and ending
  the call on hold drops the call-waiting snapshot.

## iOS native (`ios/isometrik_flutter_call/Sources/isometrik_flutter_call/`)

The Swift Package Manager layout: `ios/isometrik_flutter_call/Package.swift`
for SwiftPM apps, `ios/isometrik_flutter_call.podspec` (same sources) for
CocoaPods apps. Both depend on flutter_webrtc's `WebRTC`. The ringtone and
privacy manifest are resources of the target (`Bundle.module` under SwiftPM,
a resource bundle under CocoaPods).

Implements CallKit + PushKit parity with `ISMCallManager`:

- VoIP token lifecycle → forwarded to Dart (`voipTokenUpdated` / `voipTokenInvalidated`).
- Outgoing/incoming call UI (`CXStartCallAction`, `reportNewIncomingCall`),
  Recents (`includesCallsInRecents`) and end reasons
  (`reportCall(with:endedAt:reason:)`).
- No-answer hangup (`scheduleHangup` / `cancelScheduledHangup`) on the ringing call.
- `IsometrikCallTonePlayer` — synthesized ringback / busy / ended tones on the
  CallKit audio session.
- Call events (`call_event` rows) in the PushKit diagnostics buffer.
- `canMakeOutgoingCall` via `CXCallObserver`.

## Android (`android/src/main/kotlin/`)

- `IsometrikFlutterCallPlugin` — method / event channels, incoming call
  notification (ringtone, vibration, full-screen intent, Answer / Decline),
  audio routes, permissions, no-answer timer.
- `IsometrikOngoingCallService` — `microphone` foreground service with a
  call-style notification (chronometer, **Hang up** → `ongoingCallHangUp`).
- `IsometrikScreenCaptureService` — `mediaProjection|microphone` service for
  screen sharing.
- `IsometrikCallTonePlayer` — `ToneGenerator` tones on the voice-call stream
  (never changes the audio mode, which flutter_webrtc's AudioSwitch owns).
- `IsometrikNativeStrings` — localized notification text from
  `IsometrikCallConfiguration.nativeStrings`.

**Several engines, one call.** An app process can run more than one Flutter
engine: the UI engine (with an Activity) and background ones, such as
firebase_messaging's isolate that rings for an FCM push
(`IsometrikCallSdk.handleIncomingCallPush`). The ringing call, ringtone,
no-answer timer and ongoing-call service are process-wide (the plugin's
companion object); each engine's plugin instance is a channel to its Dart
side.

- Events the user or a timer causes (Answer, Decline, no answer) go to the
  UI engine, else to a listening engine, else wait for the next UI engine
  (`IsometrikEngineRouter.pick`, unit-tested). Answer only goes to a UI
  engine.
- When one engine ends the ringing call, the others get `incomingCallClosed`.
- A call another engine rang is handed to the UI engine as an
  `incomingVoipPush` event with `nativeCallKitReported: true` (as iOS PushKit
  does), so its Dart side knows the call without ringing it twice.
- An engine that goes away stops only what it started (tone, ongoing-call
  service); a ringing call keeps ringing for the others.
- Answer is a `PendingIntent.getActivity` on the launcher Activity (Android
  12+ forbids starting an Activity from a broadcast). The intent carries the
  call id and the time it was posted; `IsometrikEngineRouter.isFreshAccept`
  ignores a copy restored from Recents or re-delivered.

## Design principles in place

- **One facade, stable public API.** Apps use `IsometrikCallSdk`,
  `IsometrikCallController` and the widgets; repositories, the router and
  the native bridge sit behind them, so internals can change without
  breaking apps (checked by building the 0.0.1 example against each release).
- **Dependency inversion at the edges.** REST goes through
  `IsometrikHttpClient` (inject an `http.Client`), meetings through
  `IsometrikMeetingRepository` (swappable, `debugMeetingRepository` in
  tests), native through `IsometrikFlutterCallPlatform` (federated-plugin
  interface; new methods get default implementations so custom
  implementations keep compiling).
- **Typed results and events.** `IsometrikResult` (sealed success / failure,
  no exceptions across layers) and `IsometrikRoutedMeetingEvent` (sealed MQTT
  events) make every case visible to `switch`.
- **Open for extension.** Theme, strings, page config, sounds, video upgrade
  mode and logging are configuration; `IsometrikCallController` drives any
  custom UI.
- **Pure, tested decisions.** Routing rules that need no platform live in
  small units with tests: `IsometrikMeetingRouter.route`,
  `isLocalMemberEvent`, `IsometrikEngineRouter` (Kotlin),
  `IsometrikCallTonePlayer.streamFor`.

## Scaling the codebase (next steps)

Three classes are larger than they should be: `IsometrikCallSdk` (session,
REST / MQTT wiring, the incoming and call-waiting state machine, push, call
log), `IsometrikCallController` (media, audio routes, video upgrade, screen
share, permissions, tones) and `IsometrikCallPage`. They were left whole for
1.0.0 on purpose: splitting them moves the most timing-sensitive code right
before a release that has not been tested on devices yet. Because apps only
see the facade, they can be split later without breaking anyone. Suggested
order, each step behind the existing tests:

1. `IncomingCallCoordinator` — incoming, call waiting and native call events
   out of `IsometrikCallSdk` (add state-machine tests first).
2. `CallLogRecorder` and `PushIngress` (`handleIncomingCallPush`).
3. Controller collaborators: `AudioRouteController`,
   `VideoUpgradeNegotiator`, `ScreenShareController`, `ConnectionMonitor`.
4. `IsometrikCallPage`: one file per section (header, grid, controls,
   sheets).

## Extension points

- **Custom `apiBaseUrl`**: `IsometrikCallConfiguration.apiBaseUrl`.
- **Testing**: pass a mock `http.Client` to `IsometrikHttpClient(httpClient:)`,
  feed MQTT payloads to `IsometrikMqttService.handlePayload`, and route them
  with `IsometrikMeetingRouter.route`.
- **Logging**: `IsometrikLog.level` / `IsometrikLog.sink`.
- **Platform interface**: swap `IsometrikFlutterCallPlatform.instance` in tests (`plugin_platform_interface` pattern).
