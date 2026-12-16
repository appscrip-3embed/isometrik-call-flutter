# Production release checklist

For teams shipping an app built on `isometrik_flutter_call` 1.0.0. Work
through it once per app, and again when credentials, certificates or target
SDKs change. Setup details live in [INTEGRATION.md](../INTEGRATION.md).

## 1. Credentials (do first)

- [ ] **Rotate `appSecret`, `userSecret` and the license key / keyset** in the
      Isometrik dashboard. Real values were committed in `example/.env`
      (tracked since `f35021d`), and the repository is public, so they are in
      its history. Untracking the file does not remove them from history.
      Rewriting history is optional; rotating is not.
- [ ] Ship the new values from your build configuration (CI secrets,
      `--dart-define`), never from a committed file. `.env` is now ignored.
- [ ] Know the model: `appSecret`, `userSecret` and `licenseKey` are compiled
      into the app, so anyone can extract them from a release build. Limit
      what they allow on the Isometrik side, and prefer server-issued user
      tokens where Isometrik supports them.

## 2. SDK configuration

- [ ] `mqttUseTls: true` with the broker's TLS port. Without it the MQTT
      credentials and call events travel in plain text.
- [ ] Do not pass `apiDebugLog` / `apiDebugLogIncludeSecrets` in release
      (secrets are never logged in release builds, but request logs still
      cost time).
- [ ] `IsometrikLog.sink` → your crash reporter. Release builds log warnings
      and errors only, already redacted.
- [ ] `videoUpgradeMode`: `requestApproval` (WhatsApp) or `direct` (Teams).
- [ ] `IsometrikCallTheme` / `IsometrikCallStrings` and `nativeStrings`
      (Android notification text) for every language you ship.
- [ ] `IsometrikCreateMeetingRequest.defaultMeetingImageUrl` points to a
      third-party CloudFront logo. Pass `meetingImageUrl` from your own
      asset host.
- [ ] Persist `callLog` entries if you show a call history.

## 3. iOS

- [ ] Capabilities: Push Notifications; Background Modes → Voice over IP,
      Remote notifications, Audio.
- [ ] VoIP push certificate / APNs key on the Isometrik dashboard is valid for
      **production**. TestFlight and App Store builds receive VoIP pushes from
      the production APNs gateway; Xcode sets `aps-environment` to
      `production` when you archive for distribution.
- [ ] `NSMicrophoneUsageDescription`, `NSCameraUsageDescription`, and the
      `permission_handler` macros in the `Podfile` (INTEGRATION §2).
- [ ] Screen sharing: Broadcast Upload Extension, App Group, `RTC*` keys
      (INTEGRATION §7.1).
- [ ] **China storefront**: Apple does not allow CallKit apps on the China
      App Store. Remove China from the app's availability, or ship that
      region with `usePushKit: false`.
- [ ] The plugin bundles its privacy manifest. Your app still needs its own
      privacy manifest for its own API use.
- [ ] Archive once and check the console on a device for `[ISMCall]` lines;
      `VoIP PushKit completion FALLBACK` means CallKit was too slow.

## 4. Android

- [ ] **Play Console declarations**: foreground service types `microphone`
      and `mediaProjection` (needs a short video of the feature), and
      `USE_FULL_SCREEN_INTENT` (Android 14+ keeps it only for calling and
      alarm apps).
- [ ] `BLUETOOTH_CONNECT` in the app manifest, for Bluetooth headsets.
- [ ] `targetSdk` 34+ tested: the ongoing-call service starts only while the
      call screen is in the foreground (Android 14 rule).
- [ ] Release build tested on a real device (R8 is on; LiveKit / WebRTC use
      JNI).
- [ ] **Incoming calls when the app is closed** (INTEGRATION §6.2): Firebase
      in the app, FCM token registered with the server that sends call
      pushes, `onBackgroundMessage` → `handleIncomingCallPush`, high-priority
      **data** messages with a short TTL, and the cancel push when the caller
      hangs up. Ask for the notification permission at sign-in.
- [ ] Some manufacturers (Xiaomi, Oppo, Vivo, Huawei) kill background apps
      aggressively; tell users how to exempt the app from battery
      optimisation if calls drop in the background.

## 5. Known limitations

- **Android rings a closed app only with FCM.** Without the push of
  INTEGRATION §6.2, calls arrive over MQTT only while the app runs. With it,
  a force-stopped app (Settings → Force stop) still gets nothing until the
  user opens it. The ringtone plays from the app's process: if Android
  freezes the process mid-ring (cached-app freezer, Android 14+), the
  no-answer timer waits until something wakes it (Answer, Decline, the cancel
  push), and if a manufacturer kills it, the ringtone stops while the
  notification stays. A foreground service for ringing would remove both; it
  needs a `phoneCall` / `shortService` declaration and device testing.
- Android, FCM without a session in the background isolate: the caller does
  not see "Ringing", and a Decline reaches the server only when the app next
  starts (the caller rings until their own timeout).
- Android shows the in-app incoming screen only when the app passes
  `onShowIncomingCall`; otherwise the call rings as a notification. On a
  locked phone Accept asks to unlock unless `androidShowCallOverLockScreen`
  is on (read its privacy note first, INTEGRATION §6.3).
- MQTT runs at QoS 0 with a clean session (as the Swift SDK): call events
  published while a phone is reconnecting are lost. The no-answer timer and
  the 30 s peer check bound the damage; persistent sessions / QoS 1 need the
  Isometrik broker's support.
- iOS with `usePushKit: false` rings only while the app is running
  (INTEGRATION §7.0).
- Calls are not end-to-end encrypted (LiveKit media is encrypted in transit
  to the server).

## 6. Tooling to update soon

Builds pass today, with these warnings:

- Flutter will drop support for Gradle 8.14 (needs 9.1+), Android Gradle
  Plugin 8.11.1 (needs 9.0.1+) and Kotlin 2.2.20 (needs 2.3.20+). Update
  `example/android` (and your app) before the next Flutter upgrade.
- The plugin supports Swift Package Manager and CocoaPods. The example app
  still builds with CocoaPods (`enable-swift-package-manager: false` in its
  pubspec); with SwiftPM on, Flutter asks to migrate a customised `Podfile`
  by hand, so test both before switching an app.

## 7. Manual test matrix (two real devices)

Run on the release build, iOS and Android, with the other device on the other
platform at least once.

| Area | Cases |
|------|-------|
| 1:1 audio | call, answer, hang up from each side; decline (busy tone); no answer (timeout); cancel while ringing; ringback audible |
| 1:1 video | start video; audio → video in `requestApproval` (accept, decline, cancel, 30 s timeout) and `direct` |
| Group | 3, 5 and 9+ people, portrait and landscape; one invitee declines (call goes on); add people to a 1:1 |
| Background | lock the screen and switch apps mid-call: the other side still hears you; Android "Hang up" from the notification |
| Incoming | app in foreground, background, killed (iOS and Android with FCM); lock screen; answered on a second device of the same user |
| Android FCM | app swiped away: rings, Answer opens the call, Decline stops the caller ringing; caller cancels → ringing stops; MQTT and FCM both deliver → rings once; no answer → stops at the configured time |
| Call waiting | second call while on a call: decline it, accept it (first call ends), the first call ends while the second rings |
| Audio routes | speaker, earpiece, wired, Bluetooth; switch mid-call |
| Tones | ringback starts as soon as you call (other phone off: still rings back); video call ringback on the speaker; busy on decline; end tone |
| Network | Wi-Fi ↔ mobile mid-call ("Reconnecting…", then back); airplane mode for a minute (call ends); airplane mode while ending a call (leave is retried) |
| Peer lost | 1:1: kill the other app or turn its network off mid-call → this side ends after 30 s; turn it back on within 30 s → call continues |
| Android incoming screen | app open: full incoming screen, no heads-up; Accept / Decline on it; Accept from the notification closes it; caller cancels → it closes |
| History | iOS Recents shows missed / answered elsewhere; `callLog` entries match |

## 8. Rollout

- [ ] TestFlight / internal testing track first, then a staged rollout.
- [ ] Watch crash reports and `IsometrikLog` warnings for `leave … failed`,
      `accept failed` and `late success for abandoned call` during the first
      days.
