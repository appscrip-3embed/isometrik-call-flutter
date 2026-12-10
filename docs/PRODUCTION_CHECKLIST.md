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
- [ ] Some manufacturers (Xiaomi, Oppo, Vivo, Huawei) kill background apps
      aggressively; tell users how to exempt the app from battery
      optimisation if calls drop in the background.

## 5. Known limitations

- **Android incoming calls need the app running.** They arrive over MQTT, so
  a backgrounded app whose process was killed, or a force-stopped app, does
  not ring. WhatsApp-style ringing from a killed app needs high-priority FCM
  data messages from the server, plus a handler that calls
  `reportIncomingCallFromMeeting`. That is not part of this SDK yet.
- Android has no in-app incoming screen: the call rings as a notification
  (Answer / Decline; tapping the body answers). On the lock screen the
  full-screen intent opens the app.
- iOS with `usePushKit: false` rings only while the app is running
  (INTEGRATION §7.0).
- Calls are not end-to-end encrypted (LiveKit media is encrypted in transit
  to the server).

## 6. Tooling to update soon

Builds pass today, with these warnings:

- Flutter will drop support for Gradle 8.14 (needs 9.1+), Android Gradle
  Plugin 8.11.1 (needs 9.0.1+) and Kotlin 2.2.20 (needs 2.3.20+). Update
  `example/android` (and your app) before the next Flutter upgrade.
- The plugin uses CocoaPods. Flutter warns that plugins without Swift Package
  Manager support will become an error in a future version.

## 7. Manual test matrix (two real devices)

Run on the release build, iOS and Android, with the other device on the other
platform at least once.

| Area | Cases |
|------|-------|
| 1:1 audio | call, answer, hang up from each side; decline (busy tone); no answer (timeout); cancel while ringing; ringback audible |
| 1:1 video | start video; audio → video in `requestApproval` (accept, decline, cancel, 30 s timeout) and `direct` |
| Group | 3, 5 and 9+ people, portrait and landscape; one invitee declines (call goes on); add people to a 1:1 |
| Background | lock the screen and switch apps mid-call: the other side still hears you; Android "Hang up" from the notification |
| Incoming | app in foreground, background, killed (iOS); lock screen; answered on a second device of the same user |
| Call waiting | second call while on a call: decline it, accept it (first call ends), the first call ends while the second rings |
| Audio routes | speaker, earpiece, wired, Bluetooth; switch mid-call |
| Network | Wi-Fi ↔ mobile mid-call; airplane mode while ending a call (leave is retried) |
| History | iOS Recents shows missed / answered elsewhere; `callLog` entries match |

## 8. Rollout

- [ ] TestFlight / internal testing track first, then a staged rollout.
- [ ] Watch crash reports and `IsometrikLog` warnings for `leave … failed`,
      `accept failed` and `late success for abandoned call` during the first
      days.
