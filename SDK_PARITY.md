# Isometrik Call SDK parity: Web ↔ Flutter

This file is the same in both repositories:

- Web: `isometrik-call-sdk-web` (this file at the repo root)
- Flutter: `isometrik_flutter_call` (this file at the repo root)

When you change call behaviour, signalling, an endpoint or a model in one SDK,
update this table, and make the same change in the other SDK or add a backlog
row. A web user and a Flutter user can be on the same call, so a signal that
one side sends and the other ignores is a bug.

Legend: ✅ both · 🌐 web only · 📱 Flutter only · ⏳ planned · ➖ platform-specific (no sync needed)

Last audit: 2026-12-18, after Phase 3 (web 0.5.0, Flutter 1.0.0 + Unreleased).

## Matching names

| Concept | Web | Flutter |
|---|---|---|
| SDK facade | `IsometrikCallSdk` | `IsometrikCallSdk` |
| Per-call state machine | `CallEngine` (`core/engines/call-engine.ts`) | `IsometrikCallController` |
| Call UI | `<iso-call>` web component | `IsometrikCallPage`, `IsometrikIncomingCallPage` |
| MQTT → typed events | `IsometrikMeetingRouter` | `IsometrikMeetingRouter` |
| End reason | `IsometrikCallEndReason` (string union) | `IsometrikCallEndReason` (enum), same values |
| Video upgrade mode | `IsometrikVideoUpgradeMode` (string union) | `IsometrikVideoUpgradeMode` (enum), same values |
| UI texts | `IsometrikCallStrings` (`strings` on `CallEngine` and `<iso-call>`) | `IsometrikCallStrings`; shared keys have the same names and English defaults |
| Call tones config | `IsometrikCallSounds` (`callSounds`) | `IsometrikCallSounds` (`callSounds`) |
| Participants | `participants` (`IsometrikCallParticipant[]`) | `allMembers` + `meetingMembers` |

## Wire protocol (must match exactly)

| Item | Value | Status |
|---|---|---|
| MQTT topics | `/{accountId}/{projectId}/Message/{userId}`, `/…/Status/{userId}` | ✅ |
| MQTT client id | `{userId}{CALL}{deviceId}` | ✅ (web dropped a stray `$` in 0.5.0) |
| MQTT credentials | user `2{accountId}{projectId}`, password `{licenseKey}{keysetId}` | ✅ |
| Meeting actions | `meetingCreated`, `meetingEndedDueToNoUserPublishing`, `memberLeave`, `publishingStarted`, `messagePublished`, `joinRequestAccept`, `joinRequestReject` | ✅ |
| Published message bodies | `callRinging`, `requestToSwitchToVideoCall`, `…Accepted`, `…Rejected`, `…Cancelled` | ✅ (web routes `…Cancelled` since 0.5.0) |
| Hold signal | LiveKit data, topic `isometrik.hold`, `{"onHold": bool}`, reliable; re-sent to late joiners | ✅ both send and receive |
| Screen share | LiveKit track source `screen_share`; newest presenter wins; a share started within 1.5 s of another keeps the higher identity; on hold the share is muted, not stopped | ✅ both send and show |
| v2 public-meeting signals | LiveKit data, topic `isometrik.call.control.v1`, `{meetingId, body, senderId}`, reliable. Sent for v2 meetings; received for v2 meetings and for the current call | ✅ (Flutter falls back to REST before its room is up) |

## REST endpoints

| Endpoint | Web | Flutter |
|---|---|---|
| `GET /meetings/v1/meetings` (404 "No meetings found." → `[]`) | ✅ | ✅ |
| `POST /meetings/v1/meeting` | ✅ | ✅ |
| `POST /meetings/v1/accept`, `/reject`, `/publish/start`, `/publish/message` | ✅ | ✅ |
| `DELETE /meetings/v1/leave` | ✅ | ✅ |
| `POST /meetings/v1/publish/stop` (`keepMembership` rejoin) | ✅ | ✅ |
| v2: `POST /meetings/v2/meeting`, `/v2/join`, `/v2/publish/start`, `/v2/publish/stop`, `DELETE /v2/leave` | ✅ groups; `joinMeeting` always v2 | ✅ groups; `joinMeeting(publicMeeting: true)` |
| `GET/PUT /meetings/v1/members`, `GET /meetings/v1/eligible/members` | ✅ | ✅ |
| `POST /chat/user` (create user), `GET /chat/user/presignedurl/create` + HTTPS PUT upload (JPG / PNG / GIF / WebP, ≤ 10 MB) | ✅ | ✅ |
| `PATCH /chat/user` (APNs VoIP token) | ➖ | 📱 |
| `POST /streaming/v2/user/authenticate`, `GET /streaming/v2/users` | ✅ | ✅ |

## Transport behaviour

| Behaviour | Web | Flutter |
|---|---|---|
| Per-request timeout | ✅ `httpTimeoutMs` (20 s) | ✅ `httpTimeout` (20 s) |
| Late success after timeout → leave the abandoned meeting (create / accept) | ✅ | ✅ |
| Idempotent leave / reject, one retry on network / timeout / 5xx / 429 | ✅ `leaveMeetingOnce` / `rejectCallOnce` | ✅ |
| 401 on a user-token request → session expired, once per session | ✅ `events` `sessionExpired` | ✅ `sessionExpired` stream |
| Tolerant JSON (string numbers / booleans), `{meeting}` / `{data}` / `{user}` unwrapping | ✅ | ✅ |
| Redacted HTTP debug log | ⏳ | 📱 |

## Call behaviour

| Rule | Web | Flutter |
|---|---|---|
| 1:1: the peer's `memberLeave` ends a connected call at once (`completed`) | ✅ | ✅ |
| 1:1: `joinRequestReject` ends with `declined` | ✅ | ✅ |
| Group: one invitee declining or leaving does not end the call | ✅ | ✅ |
| A live 1:1 becomes a group call when someone added to it rings (`callRinging` from a person not in the room) or declines; the timer keeps running and the call no longer ends when one person leaves | ✅ | ✅ |
| Caller cancels before answer → callee stops ringing (`missed`) | ✅ | ✅ |
| Everyone drops out of the media room → "Reconnecting…", end after 30 s if nobody is back | ✅ `peerReconnecting`, `CallEngine.peerLostTimeoutMs` | ✅ `isReconnecting`, `peerLostTimeout` (1:1 only) |
| Group with nobody else left in the room | Ends after the 30 s grace (intentional on web) | Stays open (intentional on Flutter) |
| No-answer timeout (`callHangupTimeOnNoAnswerSeconds`, 60 s) | ✅ engine timer (1:1 outgoing) | ✅ native CallKit / Android timer |
| Second call while busy | Rejected + `incomingWhileBusy` event (`autoRejectWhileBusy`) | 📱 call waiting (native) |
| Video upgrade modes `requestApproval` / `direct` / `disabled`; group calls always direct | ✅ | ✅ |
| Video request: 30 s timeout → cancel signal; `cancelVideoUpgradeRequest()` | ✅ | ✅ |
| Both ask at once → both switch | ✅ | ✅ |
| Late accept (after cancel / timeout / decline) is ignored | ✅ | ✅ |
| End reason on the ended call | ✅ `endReason` | ✅ `endReason` |
| Call log (`IsometrikCallLogEntry`, one per meeting) | ✅ `events` `callLog` | ✅ `callLog` stream |
| Notices (participant joined / left in groups, invitee declined, video request declined / timed out) | ✅ engine `notice` event | ✅ |
| Outgoing LiveKit pre-connect while ringing | ✅ joins the room | ✅ warms up only (`prepareConnection`) |
| Hold: mic, camera, screen share and incoming audio paused; mute / camera state kept for resume; camera and video request blocked; pending video request withdrawn | ✅ `setHold` / `toggleHold` | ✅ |
| Screen share: one presenter, local share stops when someone else starts | ✅ `setScreenShareEnabled` (desktop browsers) | ✅ (Android, iOS broadcast extension) |
| Call tones: ringback while an outgoing call rings, busy on a 1:1 decline, ended when the peer hangs up / is lost; none when you hang up | ✅ Web Audio, replaceable `tonePlayer` | ✅ native |
| Participants: invited members + room presence; refresh on join / leave; adding people makes the call multi-party | ✅ `participants`, `fetchMeetingMembers`, `addMembers` | ✅ `allMembers`, `fetchMeetingMembers`, `addMembers` |
| Device choice | ✅ `selectMediaDevice` (mic, speaker via `setSinkId`, camera) | ✅ audio routes (earpiece / speaker / Bluetooth) |
| Camera flip | ✅ `switchCamera` (phones: facing mode; desktop: next camera) | ✅ `flipCamera` |
| Connect to a backend-provisioned meeting, `publishingAlreadyStarted` | ✅ `connectToMeeting` | ✅ `connectCall` |
| Stop publishing, stay a member | ✅ `leaveCall({ keepMembership })` | ✅ `endCall(keepMembership:)` |
| Group detection and naming: `customType` GroupCall, > 2 members, or a title (`meetingDescription` other than `NA`) when the member list is missing; a title with two members stays 1:1; name = title, then member names, then "Group call" | ✅ `isGroupMeeting`, `groupTitle` | ✅ |
| `meetingImageUrl` on create (blank → default image) | ✅ | ✅ |

## Configuration

| Option | Web | Flutter |
|---|---|---|
| `accountId`, `projectId`, `keysetId`, `licenseKey`, `appSecret`, `userSecret`, `apiBaseUrl`, `mqttHost`, `mqttPort`, `streamingUrl`, `callHangupTimeOnNoAnswerSeconds`, `blurIncomingUi` | ✅ | ✅ |
| `videoUpgradeMode` (+ deprecated `videoCallOption`) | ✅ | ✅ |
| HTTP timeout | ✅ `httpTimeoutMs` | ✅ `httpTimeout` |
| MQTT transport | ➖ `mqttPath`, `mqttUseSSL` (WebSocket) | ➖ `mqttUseTls` (TCP) |
| `callSounds` (ringback / busy / ended) | ✅ (`false` = all off) | ✅ (`IsometrikCallSounds.none()`) |
| CallKit / Android / native strings options | ➖ | 📱 |

## UI

| Feature | Web `<iso-call>` | Flutter `IsometrikCallPage` |
|---|---|---|
| Mute, camera, end, incoming accept / reject, video-upgrade prompt | ✅ | ✅ |
| Remote hold banner | ✅ `remote-on-hold` | ✅ |
| Remote screen share on the main stage | ✅ | ✅ |
| Blur video while an incoming call rings | ✅ `blur-incoming` | ✅ |
| Group grid | ✅ (paged) | ✅ |
| Hold (⋯ menu) with "Call on hold" banner and Resume | ✅ | ✅ |
| Screen-share button, "You're sharing" banner, "… is presenting" label | ✅ | ✅ |
| Flip-camera button | ✅ `can-switch-camera` | ✅ |
| Add people, participants panel (connected / not connected / left / on hold / presenting) | ✅ `peopleSource`, `participants` | ✅ |
| Device picker | ✅ microphone, speaker, camera in the ⋯ menu | ✅ audio output |
| Localizable strings | ✅ `strings` property | ✅ `IsometrikCallStrings` |
| Toasts for notices | ✅ `showNotice()` / `showToast()` | ✅ |
| Cancel a pending video request from the UI | ✅ banner Cancel | ✅ camera button |
| Minimize / floating window | ➖ (host page decides) | 📱 |
| Zoom a shared screen | ⏳ | 📱 |
| Audio autoplay unlock | ➖ 🌐 | ➖ |

## Intentional differences

- **`createMeeting` defaults.** Web sends `pushNotifications: true, autoTerminate: false`. Flutter sends `pushNotifications: false, autoTerminate: true`. This was decided on 2026-12-18 and is kept on purpose; do not "fix" one side to match the other.
- **LiveKit publish tuning.** Web uses 720p, 1.5 Mbps, 30 fps. Flutter uses 720p, 2 Mbps, 15 fps, with adaptiveStream and dynacast.
- **Group call left alone.** Web ends it after the 30 s grace; Flutter keeps it open.
- **Busy handling.** Flutter has native call waiting; web rejects the second call.
- **Outgoing pre-connect.** Web joins the LiveKit room while the call rings. Flutter only warms up the connection (DNS, TLS, region), because joining early would publish the microphone before the call is answered.
- **Joining from a list.** Web `joinMeeting` always uses v2. Flutter `joinMeeting` uses v1 `/accept` unless `publicMeeting: true` or the meeting was created or joined on v2 by this device.
- **Tones.** Web synthesizes ringback / busy / ended with Web Audio (North American ringback, 440 + 480 Hz); Flutter plays native tones. The trigger rules are the same.
- **Device choice.** Web picks any microphone, speaker or camera the browser lists; Flutter picks an audio route. Speaker choice needs `setSinkId` (not in Safari).
- **Screen share platforms.** Web shares from desktop browsers only (`getDisplayMedia`); phone browsers cannot share.

## Backlog

**Phase 2: shared layer (no UI)**: done on 2026-12-18 (see the tables above).

**Phase 3: web UI**: done on 2026-12-18 (see the tables above).

**Later (not planned yet)**
- Web: zoom a shared screen; redacted HTTP debug log.

**To verify in a browser and on devices (Phase 3)**
- Web hold ↔ Flutter: each side sees the other's hold banner and hears nothing while held; late joiners see it too.
- Web screen share → Flutter shows it as the main stage; a Flutter share stops a web share and the other way round.
- Speaker choice in Chrome / Edge; tones after a user gesture in Chrome, Safari and Firefox.

**To verify against the backend and on devices**
- Callees accept a v2 group (created on web or Flutter) through v1 `/accept`, as web callees already did. Check a Flutter ↔ Flutter group and a mixed group end to end now that Flutter creates groups on v2.
- A Flutter member of a web-created group receives the creator's LiveKit-data signals.
