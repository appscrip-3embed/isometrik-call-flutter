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

## iOS native (`ios/Classes/`)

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

## Extension points

- **Custom `apiBaseUrl`**: `IsometrikCallConfiguration.apiBaseUrl`.
- **Testing**: pass a mock `http.Client` to `IsometrikHttpClient(httpClient:)`,
  feed MQTT payloads to `IsometrikMqttService.handlePayload`, and route them
  with `IsometrikMeetingRouter.route`.
- **Logging**: `IsometrikLog.level` / `IsometrikLog.sink`.
- **Platform interface**: swap `IsometrikFlutterCallPlatform.instance` in tests (`plugin_platform_interface` pattern).
