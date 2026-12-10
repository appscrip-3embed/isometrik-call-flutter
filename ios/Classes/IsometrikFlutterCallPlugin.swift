import AVFAudio
import CallKit
import Flutter
import Foundation
import PushKit
import UIKit
import WebRTC

// MARK: - PushKit diagnostics (UserDefaults ring buffer)
//
/// Persists lightweight traces across crashes / force-quits so the example **Settings → diagnostics**
/// (or Dart `getIosPushKitDiagnostics`) can show last VoIP payloads (keys only), CallKit outcomes,
/// and app state — without streaming large secrets through the Flutter event sink.
///
/// **Rows:** `pushkit_delegate_invoked` (OS delivered to delegate, before main/CallKit), then
/// `pushkit` / `pushkit_simulator` / `pushkit_completion_timeout` as handling proceeds.
///
/// **Reuse:** Extend `appendPushKitDiag` fields if new failure modes need capture; keep records plist/JSON safe.
private enum IsometrikPushKitDiagnosticsStore {
  static let defaultsKey = "isometrik_flutter_call.pushkit_diag_v1"
  static let maxRecords = 40

  static func read() -> [[String: Any]] {
    guard let data = UserDefaults.standard.data(forKey: defaultsKey),
      let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    else {
      return []
    }
    return arr
  }

  static func clear() {
    UserDefaults.standard.removeObject(forKey: defaultsKey)
  }

  /// - Parameter record: Must be JSON-serializable (String, number, bool, array, dict of same).
  static func append(record: [String: Any]) {
    var rows = read()
    rows.insert(record, at: 0)
    if rows.count > maxRecords {
      rows = Array(rows.prefix(maxRecords))
    }
    guard JSONSerialization.isValidJSONObject(rows),
      let data = try? JSONSerialization.data(withJSONObject: rows)
    else {
      NSLog("[ISMCall] diagnostics: skipped append (invalid JSON)")
      return
    }
    UserDefaults.standard.set(data, forKey: defaultsKey)
  }

  /// ISO-8601 for JSON / Dart `DateTime.parse`.
  static func nowIso8601() -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.string(from: Date())
  }
}

/// CallKit and PushKit only. MQTT uses the same broker/topics as ISMMQTT.swift but runs in
/// Dart (IsometrikMqttService + IsometrikMeetingRouter), matching MQTT+ISMCall.swift routing.
public class IsometrikFlutterCallPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private var methodChannel: FlutterMethodChannel?
  private var eventChannel: FlutterEventChannel?
  private var eventSink: FlutterEventSink?
  /// Call events emitted before Dart listens (killed-state PushKit / CallKit Accept).
  /// Replayed in order from `onListen`.
  private var pendingCallEvents: [[String: Any]] = []

  private var pushRegistry: PKPushRegistry?
  private let callController = CXCallController()
  /// Reconfigured on `initialize` (Recents, icon) — see `makeProviderConfiguration`.
  private let provider = CXProvider(
    configuration: IsometrikFlutterCallPlugin.makeProviderConfiguration([:])
  )

  /// CallKit shows the **host app's** display name (no hard-coded SDK name).
  static func makeProviderConfiguration(_ cfg: [String: Any]) -> CXProviderConfiguration {
    let config = CXProviderConfiguration()
    config.supportsVideo = true
    config.maximumCallGroups = 1
    // Allow call waiting while an active call exists (End & Accept flow).
    config.maximumCallsPerCallGroup = 2
    config.supportedHandleTypes = [.generic]
    // Incoming, outgoing and missed calls appear in the Phone app's Recents.
    config.includesCallsInRecents = cfg["includeCallsInRecents"] as? Bool ?? true
    if let name = cfg["callKitIconTemplateImageName"] as? String, !name.isEmpty {
      if let image = UIImage(named: name) {
        config.iconTemplateImageData = image.pngData()
      } else {
        NSLog("[ISMCall] callKitIconTemplateImageName '%@' not found in the app's assets", name)
      }
    }
    return config
  }

  /// Ringing incoming call (cleared on answer / end) — the no-answer timer
  /// must hit this call, never the call already in progress.
  private var ringingIncomingUUID: UUID?
  /// Per-call bookkeeping for the call-event diagnostics rows.
  private var callStartedAt: [UUID: Date] = [:]
  private var callConnectedAt: [UUID: Date] = [:]
  private var outgoingCallUUIDs: Set<UUID> = []
  /// Video flag per ringing call, applied when it is answered (call waiting
  /// must not overwrite the flag of the call in progress).
  private var incomingHasVideo: [UUID: Bool] = [:]

  private var activeCallUUID: UUID?
  private var activeCallId: String?
  private var outgoingCallUUID: UUID?
  private var callIdByUUID: [UUID: String] = [:]
  /// Hex VoIP credential from PushKit `didUpdate`. Cleared **only** in `didInvalidatePushToken`.
  ///
  /// **Not cleared on Flutter `unregisterVoipToken`** (logout): the OS rarely calls `didUpdate` again until
  /// rotation, so retaining this lets us replay `voipTokenUpdated` once Dart reconnects listeners or calls
  /// `registerForVoipPushes` — matching Dart `PATCH /chat/user` after `updateUserSession`.
  private var lastPushKitVoipTokenHex: String?
  private var userId: String?
  private var userToken: String?
  private var configuration: [String: Any] = [:]
  private let callObserver = CXCallObserver()
  private var hangupWorkItem: DispatchWorkItem?
  /// True when PushKit path already called `reportNewIncomingCall` for this VoIP push.
  /// Dart reads via `wasCallKitReportedNatively` to avoid duplicate CallKit UI.
  private var nativeCallKitReported: Bool = false
  /// Last known call uses video — drives `AVAudioSession` mode during WebRTC reactivation.
  private var activeCallHasVideo: Bool = false

  /// CallKit banner text last shown for an **incoming** ring — echoed on `callAnswered` so Flutter can
  /// render the same name when REST accept bodies omit initiator fields (common on cold VoIP wake).
  private var lastCallKitIncomingDisplayName: String?

  /// Fires every foreground transition — Dart uses this when the in-call UI has no
  /// [WidgetsBindingObserver] (e.g. locked device + minimized PiP, or terminated → VoIP wake).
  private var didBecomeActiveObserver: NSObjectProtocol?
  private var audioRouteChangeObserver: NSObjectProtocol?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let methodChannel = FlutterMethodChannel(
      name: "isometrik_flutter_call",
      binaryMessenger: registrar.messenger()
    )
    let eventChannel = FlutterEventChannel(
      name: "isometrik_flutter_call/events",
      binaryMessenger: registrar.messenger()
    )
    let instance = IsometrikFlutterCallPlugin()
    instance.methodChannel = methodChannel
    instance.eventChannel = eventChannel
    eventChannel.setStreamHandler(instance)
    registrar.addMethodCallDelegate(instance, channel: methodChannel)
    instance.provider.setDelegate(instance, queue: nil)
    // Foreground events are not delivered through CallKit — needed so LiveKit/WebRTC can
    // re-sync mic + speaker after unlock / app resume (PushKit answer from lock screen).
    instance.didBecomeActiveObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.didBecomeActiveNotification,
      object: nil,
      queue: .main
    ) { [weak instance] _ in
      instance?.sendEvent(type: "iosAppBecameActive", payload: [
        "reason": "UIApplication.didBecomeActiveNotification",
      ])
    }
    /// **Critical:** `PKPushRegistry` must exist early (before Dart runs `registerForVoipPushes`), or a
    /// VoIP wake on a terminated app can miss the delegate and violate PushKit lifecycle expectations.
    instance.ensureVoipPushRegistryConfigured()
    // Native VoIP audio watchdog — does not rely on Flutter timers when backgrounded / locked.
    IsometrikVoipAudioCoordinator.shared.isCallKitCallActive = { [weak instance] in
      instance?.activeCallUUID != nil
    }
    instance.installAudioRouteChangeObserver()
  }

  private func installAudioRouteChangeObserver() {
    if audioRouteChangeObserver != nil { return }
    audioRouteChangeObserver = NotificationCenter.default.addObserver(
      forName: AVAudioSession.routeChangeNotification,
      object: AVAudioSession.sharedInstance(),
      queue: .main
    ) { [weak self] _ in
      self?.emitSpeakerRouteFromAudioSession()
    }
  }

  /// Sync Dart UI when user changes route from Control Center / headset connect.
  private func emitSpeakerRouteFromAudioSession() {
    guard activeCallUUID != nil else { return }
    let onSpeaker = IsometrikVoipAudioCoordinator.shared.isBuiltInSpeakerActive()
    sendEvent(type: "speakerUpdated", payload: [
      "isSpeakerOn": onSpeaker,
      "callId": activeCallId as Any,
    ])
    sendEvent(type: "audioRoutesChanged", payload: [
      "routes": IsometrikVoipAudioCoordinator.shared.availableAudioRoutes(),
      "callId": activeCallId as Any,
    ])
  }

  public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    eventSink = events
    replayPushKitVoipTokenToDartIfAvailable()
    flushPendingCallEvents()
    return nil
  }

  public func onCancel(withArguments arguments: Any?) -> FlutterError? {
    eventSink = nil
    return nil
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "initialize":
      configuration = call.arguments as? [String: Any] ?? [:]
      provider.configuration = Self.makeProviderConfiguration(configuration)
      result(nil)
    case "updateUserSession":
      let args = call.arguments as? [String: Any] ?? [:]
      userId = args["userId"] as? String
      userToken = args["userToken"] as? String
      result(nil)
    case "registerForVoipPushes":
      registerForVoipPushes()
      result(nil)
    case "unregisterVoipToken":
      // Keep `lastPushKitVoipTokenHex` — see property note (replay after re-login).
      sendEvent(type: "voipTokenInvalidated", payload: [:])
      result(nil)
    case "reportIncomingCall":
      let args = call.arguments as? [String: Any] ?? [:]
      guard let callerName = args["callerName"] as? String,
        let callId = args["callId"] as? String
      else {
        result(FlutterError(code: "invalid_args", message: "callerName and callId are required", details: nil))
        return
      }
      let hasVideo = args["hasVideo"] as? Bool ?? false
      let metadata = args["metadata"] as? [String: Any] ?? [:]
      let displayName = resolvedIncomingDisplayName(baseCallerName: callerName, metadata: metadata)
      reportIncomingCall(callerName: displayName, callId: callId, hasVideo: hasVideo, metadata: metadata, result: result)
    case "startOutgoingCall":
      let args = call.arguments as? [String: Any] ?? [:]
      guard let calleeName = args["calleeName"] as? String,
        let callId = args["callId"] as? String
      else {
        result(FlutterError(code: "invalid_args", message: "calleeName and callId are required", details: nil))
        return
      }
      let hasVideo = args["hasVideo"] as? Bool ?? false
      startOutgoingCall(calleeName: calleeName, callId: callId, hasVideo: hasVideo, metadata: args["metadata"] as? [String: Any] ?? [:], result: result)
    case "endCurrentCall":
      let args = call.arguments as? [String: Any] ?? [:]
      endCurrentCall(
        callId: args["callId"] as? String,
        reason: args["reason"] as? String ?? "local",
        result: result
      )
    case "setMute":
      let args = call.arguments as? [String: Any] ?? [:]
      setMute(args["isMuted"] as? Bool ?? false, result: result)
    case "setSpeaker":
      let args = call.arguments as? [String: Any] ?? [:]
      setSpeaker(args["isSpeakerOn"] as? Bool ?? false, result: result)
    case "getAudioRoutes":
      result(IsometrikVoipAudioCoordinator.shared.availableAudioRoutes())
    case "setAudioRoute":
      let args = call.arguments as? [String: Any] ?? [:]
      guard let routeId = args["routeId"] as? String, !routeId.isEmpty else {
        result(FlutterError(code: "invalid_args", message: "routeId is required", details: nil))
        return
      }
      if IsometrikVoipAudioCoordinator.shared.selectAudioRoute(id: routeId) {
        result(nil)
      } else {
        result(FlutterError(code: "route_unavailable", message: "Audio route \(routeId) is not available", details: nil))
      }
    case "canMakeOutgoingCall":
      result(canMakeOutgoingCall())
    case "reportOutgoingCallConnected":
      reportOutgoingCallConnected(result: result)
    case "scheduleHangup":
      let args = call.arguments as? [String: Any] ?? [:]
      let seconds = args["seconds"] as? Double ?? 60
      scheduleHangup(seconds: seconds)
      result(nil)
    case "cancelScheduledHangup":
      cancelScheduledHangup()
      result(nil)
    case "wasCallKitReportedNatively":
      result(nativeCallKitReported)
      nativeCallKitReported = false
    case "iosBeginVoipCallAudio":
      let args = call.arguments as? [String: Any] ?? [:]
      if let hv = args["hasVideo"] as? Bool { activeCallHasVideo = hv }
      let preferSpeaker = args["preferSpeaker"] as? Bool ?? activeCallHasVideo
      IsometrikVoipAudioCoordinator.shared.beginCall(
        hasVideo: activeCallHasVideo,
        preferSpeaker: preferSpeaker
      )
      result(nil)
    case "iosRefreshVoipCallAudio":
      let args = call.arguments as? [String: Any] ?? [:]
      if let hv = args["hasVideo"] as? Bool { activeCallHasVideo = hv }
      let preferSpeaker = args["preferSpeaker"] as? Bool ?? activeCallHasVideo
      let hardReset = args["hardReset"] as? Bool ?? false
      IsometrikVoipAudioCoordinator.shared.refresh(
        hasVideo: activeCallHasVideo,
        preferSpeaker: preferSpeaker,
        hardReset: hardReset
      )
      result(nil)
    case "iosEndVoipCallAudio":
      IsometrikVoipAudioCoordinator.shared.endCall()
      result(nil)
    case "iosHandoffVoipCallAudioToLiveKit":
      IsometrikVoipAudioCoordinator.shared.handoffToLiveKit()
      result(nil)
    case "reactivateIosCallAudioSession":
      // Legacy Dart API — maps to refresh (prefer `iosRefreshVoipCallAudio` + `hardReset`).
      let args = call.arguments as? [String: Any] ?? [:]
      if let hv = args["hasVideo"] as? Bool { activeCallHasVideo = hv }
      let preferSpeaker = args["preferSpeaker"] as? Bool ?? activeCallHasVideo
      let hardReset = args["hardReset"] as? Bool ?? false
      IsometrikVoipAudioCoordinator.shared.refresh(
        hasVideo: activeCallHasVideo,
        preferSpeaker: preferSpeaker,
        hardReset: hardReset
      )
      result(nil)
    case "startIncomingRinger":
      let args = call.arguments as? [String: Any] ?? [:]
      IsometrikIncomingRinger.shared.start(inCall: args["inCall"] as? Bool ?? false)
      result(nil)
    case "stopIncomingRinger":
      IsometrikIncomingRinger.shared.stop()
      result(nil)
    case "startCallTone":
      let args = call.arguments as? [String: Any] ?? [:]
      guard let tone = IsometrikCallTonePlayer.Tone(rawValue: args["tone"] as? String ?? "") else {
        result(FlutterError(code: "invalid_args", message: "unknown tone", details: nil))
        return
      }
      IsometrikCallTonePlayer.shared.play(
        tone,
        speaker: args["speaker"] as? Bool ?? false,
        callKitCallActive: activeCallUUID != nil && !isSimulatorEnvironment()
      )
      result(nil)
    case "stopCallTone":
      let args = call.arguments as? [String: Any] ?? [:]
      IsometrikCallTonePlayer.shared.stop(restoreSession: args["restoreAudioMode"] as? Bool ?? false)
      result(nil)
    case "startOngoingCallService", "stopOngoingCallService":
      // Android only: iOS keeps call audio alive through CallKit + the `voip` / `audio` background modes.
      result(nil)
    case "getIosPushKitDiagnostics":
      let rows = IsometrikPushKitDiagnosticsStore.read()
      result(Self.sanitizeForStandardMessageCodec(rows))
    case "clearIosPushKitDiagnostics":
      IsometrikPushKitDiagnosticsStore.clear()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Mirrors `ISMCallManager.canMakeAOutgoingCall()`.
  private func canMakeOutgoingCall() -> Bool {
    // Ignore stale ended calls. Without this, iOS can keep historical calls in
    // CXCallObserver briefly and Flutter incorrectly sees "already on call".
    if callObserver.calls.contains(where: { !$0.hasEnded && ($0.hasConnected || $0.isOutgoing) }) {
      return false
    }
    return true
  }

  /// True on iOS Simulator. Uses compile-time `targetEnvironment` plus
  /// `SIMULATOR_DEVICE_NAME` so we skip CallKit when the runtime is the Simulator even
  /// if a specific build slice misreports the simulator flag (CallKit outgoing often fails
  /// on Simulator; Flutter should still open in-app call UI).
  private func isSimulatorEnvironment() -> Bool {
    #if targetEnvironment(simulator)
      return true
    #else
      let name = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? ""
      return !name.isEmpty
    #endif
  }

  /// Mirrors `startTheCall()` — report outgoing connected.
  private func reportOutgoingCallConnected(result: @escaping FlutterResult) {
    guard outgoingCallUUID != nil || activeCallUUID != nil else {
      result(nil)
      return
    }
    let connectedCallId = callIdForAction(uuid: outgoingCallUUID ?? activeCallUUID)
    if let uuid = outgoingCallUUID ?? activeCallUUID {
      if !isSimulatorEnvironment() {
        provider.reportOutgoingCall(with: uuid, connectedAt: Date())
      }
      if callConnectedAt[uuid] == nil {
        callConnectedAt[uuid] = Date()
        recordCallEvent("outgoing_connected", uuid: uuid)
      }
    }
    outgoingCallUUID = nil
    sendEvent(type: "outgoingCallConnected", payload: ["callId": connectedCallId as Any])
    result(nil)
  }

  /// Mirrors `scheduleCallHangup`.
  private func scheduleHangup(seconds: TimeInterval) {
    cancelScheduledHangup()
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      // Nobody answered: the ringing incoming call (shows as missed in
      // Recents) or the outgoing call still dialling.
      if let uuid = self.ringingIncomingUUID ?? self.outgoingCallUUID ?? self.activeCallUUID {
        self.reportCallEnded(uuid: uuid, reason: .unanswered, reasonName: "unanswered")
      }
      self.sendEvent(type: "scheduledHangupFired", payload: [:])
    }
    hangupWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
  }

  private func cancelScheduledHangup() {
    hangupWorkItem?.cancel()
    hangupWorkItem = nil
  }

  private func callId(for uuid: UUID?) -> String? {
    guard let uuid else { return nil }
    return callIdByUUID[uuid]
  }

  private func callIdForAction(uuid: UUID?) -> String? {
    guard let uuid else { return nil }
    if let mapped = callIdByUUID[uuid] {
      return mapped
    }
    // Never reuse activeCallId for a different UUID; that can misroute
    // waiting-call End/Accept actions to the wrong meeting.
    if activeCallUUID == uuid {
      return activeCallId
    }
    return nil
  }

  private func endCall(uuid: UUID, completion: (() -> Void)? = nil) {
    let endedCallId = callIdForAction(uuid: uuid)
    if isSimulatorEnvironment() {
      if activeCallUUID == uuid {
        IsometrikVoipAudioCoordinator.shared.endCall()
      }
      recordCallEnded(uuid: uuid, reasonName: "local")
      clearCallState(uuid: uuid)
      sendEvent(type: "callEnded", payload: ["callId": endedCallId as Any, "reason": "local"])
      completion?()
      return
    }
    let action = CXEndCallAction(call: uuid)
    let transaction = CXTransaction(action: action)
    callController.request(transaction) { [weak self] error in
      guard let self else {
        completion?()
        return
      }
      // Success: `perform CXEndCallAction` already emitted `callEnded` —
      // emitting again here made Dart process every local hang-up twice.
      if let error {
        NSLog("[ISMCall] CXEndCallAction failed (\(error.localizedDescription)); reporting end")
        self.provider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
        self.recordCallEnded(uuid: uuid, reasonName: "local")
        self.clearCallState(uuid: uuid)
        self.sendEvent(type: "callEnded", payload: ["callId": endedCallId as Any, "reason": "local"])
      }
      completion?()
    }
  }

  /// Ends [uuid] on behalf of the system (not a user action) with a CallKit
  /// reason, so Recents shows it correctly (missed, answered elsewhere, …).
  private func reportCallEnded(uuid: UUID, reason: CXCallEndedReason, reasonName: String) {
    let endedCallId = callIdForAction(uuid: uuid)
    if activeCallUUID == uuid {
      IsometrikVoipAudioCoordinator.shared.endCall()
    }
    if !isSimulatorEnvironment() {
      provider.reportCall(with: uuid, endedAt: Date(), reason: reason)
    }
    recordCallEnded(uuid: uuid, reasonName: reasonName)
    clearCallState(uuid: uuid)
    sendEvent(type: "callEnded", payload: ["callId": endedCallId as Any, "reason": reasonName])
  }

  /// Forgets [uuid]. When another call remains (call waiting), it becomes
  /// the active one so mute / end still reach a live call.
  private func clearCallState(uuid: UUID) {
    callIdByUUID[uuid] = nil
    callStartedAt[uuid] = nil
    callConnectedAt[uuid] = nil
    outgoingCallUUIDs.remove(uuid)
    if ringingIncomingUUID == uuid { ringingIncomingUUID = nil }
    if outgoingCallUUID == uuid { outgoingCallUUID = nil }
    if activeCallUUID == uuid {
      activeCallUUID = nil
      activeCallId = nil
      if let (remaining, remainingId) = callIdByUUID.first(where: { $0.key != ringingIncomingUUID }) {
        activeCallUUID = remaining
        activeCallId = remainingId
      }
    }
    if callIdByUUID.isEmpty {
      lastCallKitIncomingDisplayName = nil
    }
  }

  private static func endedReason(from raw: String) -> CXCallEndedReason? {
    switch raw {
    case "remoteEnded": return .remoteEnded
    case "unanswered": return .unanswered
    case "answeredElsewhere": return .answeredElsewhere
    case "declinedElsewhere": return .declinedElsewhere
    case "failed": return .failed
    default: return nil
    }
  }

  // MARK: Call event diagnostics (same store as PushKit rows)

  private func recordCallEvent(_ event: String, uuid: UUID, extra: [String: Any] = [:]) {
    var row: [String: Any] = [
      "ts": IsometrikPushKitDiagnosticsStore.nowIso8601(),
      "incomingPath": "call_event",
      "event": event,
      "direction": outgoingCallUUIDs.contains(uuid) ? "outgoing" : "incoming",
      "callId": callIdForAction(uuid: uuid) ?? "",
    ]
    for (k, v) in extra { row[k] = v }
    IsometrikPushKitDiagnosticsStore.append(
      record: Self.sanitizeForStandardMessageCodec(row) as? [String: Any] ?? row
    )
  }

  private func recordCallEnded(uuid: UUID, reasonName: String) {
    let now = Date()
    var extra: [String: Any] = ["reason": reasonName]
    if let connected = callConnectedAt[uuid] {
      extra["durationSec"] = Int(now.timeIntervalSince(connected))
    } else {
      extra["connected"] = false
    }
    if let started = callStartedAt[uuid] {
      extra["sinceStartSec"] = Int(now.timeIntervalSince(started))
    }
    recordCallEvent("ended", uuid: uuid, extra: extra)
  }

  /// Registers once on the **main queue** so CallKit-facing delegate work stays main-aligned.
  /// Idempotent — safe when Dart calls [registerForVoipPushes] after plugin startup.
  ///
  /// **Reuse:** Also invoked from `register(with:)` so terminated-app VoIP wakes always have a registry.
  private func ensureVoipPushRegistryConfigured() {
    if isSimulatorEnvironment() {
      return
    }
    guard pushRegistry == nil else { return }
    let registry = PKPushRegistry(queue: .main)
    registry.delegate = self
    registry.desiredPushTypes = [.voIP]
    pushRegistry = registry
    NSLog("[ISMCall] PKPushRegistry configured at plugin load (early VoIP readiness)")
  }

  /// PushKit is not usable on Simulator; skip registration so Dart can still run.
  private func registerForVoipPushes() {
    ensureVoipPushRegistryConfigured()
    replayPushKitVoipTokenToDartIfAvailable()
  }

  /// Re-emit PushKit credential if we already received one — typical after cold start subscribe or logout/login
  /// (OS usually does **not** call `didUpdate` again for the same credential).
  private func replayPushKitVoipTokenToDartIfAvailable() {
    if isSimulatorEnvironment() {
      return
    }
    guard let hex = lastPushKitVoipTokenHex else { return }
    sendEvent(type: "voipTokenUpdated", payload: [
      "token": hex,
      "userId": userId as Any,
      "hasSession": userToken != nil,
      "replay": true,
    ])
  }

  private func rememberIncomingCallKitDisplayName(_ raw: String) {
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if !t.isEmpty {
      lastCallKitIncomingDisplayName = t
    }
  }

  private func reportIncomingCall(
    callerName: String,
    callId: String,
    hasVideo: Bool,
    metadata: [String: Any],
    result: @escaping FlutterResult
  ) {
    // Simulator: skip CallKit UI; emit the same Dart events so the app can show in-app call UI.
    if isSimulatorEnvironment() {
      let uuid = UUID()
      callIdByUUID[uuid] = callId
      activeCallUUID = uuid
      activeCallId = callId
      activeCallHasVideo = hasVideo
      rememberIncomingCallKitDisplayName(callerName)
      sendEvent(type: "incomingCallReported", payload: [
        "callId": callId,
        "callerName": callerName,
        "hasVideo": hasVideo,
        "metadata": metadata,
      ])
      result(nil)
      return
    }
    let update = CXCallUpdate()
    update.remoteHandle = CXHandle(type: .generic, value: callerName)
    update.localizedCallerName = callerName
    update.hasVideo = hasVideo
    let uuid = UUID()
    callIdByUUID[uuid] = callId
    provider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
      if let error {
        self?.callIdByUUID[uuid] = nil
        result(FlutterError(code: "callkit_error", message: error.localizedDescription, details: nil))
        return
      }
      guard let self else {
        result(nil)
        return
      }
      // Call waiting: keep the call in progress as the active one until
      // this call is answered (same rule as the PushKit path).
      if self.activeCallUUID == nil {
        self.activeCallUUID = uuid
        self.activeCallId = callId
        self.activeCallHasVideo = hasVideo
      }
      self.ringingIncomingUUID = uuid
      self.callStartedAt[uuid] = Date()
      self.incomingHasVideo[uuid] = hasVideo
      self.rememberIncomingCallKitDisplayName(callerName)
      self.sendEvent(type: "incomingCallReported", payload: [
        "callId": callId,
        "callerName": callerName,
        "hasVideo": hasVideo,
        "metadata": metadata,
      ])
      result(nil)
    }
  }

  /// CallKit line 2 for a Dart-reported call: the group name for a group call
  /// (like WhatsApp / Teams — never the caller, never a "(Group)" suffix),
  /// otherwise the caller name Dart resolved.
  private func resolvedIncomingDisplayName(
    baseCallerName: String,
    metadata: [String: Any]
  ) -> String {
    return Self.voipGroupTitle(from: metadata) ?? baseCallerName
  }

  /// Group name from a meeting / VoIP payload, or nil for a 1:1 call.
  ///
  /// Same rule as Dart `IsometrikMeeting.isGroupMeeting`: 1:1 meetings always
  /// carry the placeholder description `"NA"`, so a real title means a group.
  /// **Reuse:** PushKit → CallKit and Dart → `reportIncomingCall` both use this.
  static func voipGroupTitle(from payload: [String: Any]) -> String? {
    for key in ["meetingDescription", "groupName", "conversationTitle"] {
      guard let raw = payload[key] as? String else { continue }
      let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if !title.isEmpty && title.uppercased() != "NA" { return title }
    }
    return nil
  }

  private func startOutgoingCall(
    calleeName: String,
    callId: String,
    hasVideo: Bool,
    metadata: [String: Any],
    result: @escaping FlutterResult
  ) {
    // Simulator: skip CallKit transactions; keep state + events aligned with device so Flutter can open call UI.
    if isSimulatorEnvironment() {
      let uuid = UUID()
      callIdByUUID[uuid] = callId
      activeCallUUID = uuid
      outgoingCallUUID = uuid
      outgoingCallUUIDs.insert(uuid)
      callStartedAt[uuid] = Date()
      activeCallId = callId
      activeCallHasVideo = hasVideo
      lastCallKitIncomingDisplayName = nil
      sendEvent(type: "outgoingCallStarted", payload: [
        "callId": callId,
        "calleeName": calleeName,
        "hasVideo": hasVideo,
        "metadata": metadata,
      ])
      result(nil)
      return
    }
    let uuid = UUID()
    let handle = CXHandle(type: .generic, value: calleeName)
    let action = CXStartCallAction(call: uuid, handle: handle)
    action.isVideo = hasVideo
    let transaction = CXTransaction(action: action)
    callIdByUUID[uuid] = callId
    callController.request(transaction) { [weak self] error in
      if let error {
        self?.callIdByUUID[uuid] = nil
        result(FlutterError(code: "callkit_error", message: error.localizedDescription, details: nil))
        return
      }
      guard let self else {
        result(nil)
        return
      }
      self.provider.reportOutgoingCall(with: uuid, startedConnectingAt: Date())
      // Name + video flag for the CallKit screen and the Recents entry.
      let update = CXCallUpdate()
      update.remoteHandle = handle
      update.localizedCallerName = calleeName
      update.hasVideo = hasVideo
      self.provider.reportCall(with: uuid, updated: update)
      self.lastCallKitIncomingDisplayName = nil
      self.activeCallUUID = uuid
      self.outgoingCallUUID = uuid
      self.outgoingCallUUIDs.insert(uuid)
      self.callStartedAt[uuid] = Date()
      self.activeCallId = callId
      self.activeCallHasVideo = hasVideo
      self.recordCallEvent("outgoing_started", uuid: uuid, extra: ["hasVideo": hasVideo])
      self.sendEvent(type: "outgoingCallStarted", payload: [
        "callId": callId,
        "calleeName": calleeName,
        "hasVideo": hasVideo,
        "metadata": metadata,
      ])
      result(nil)
    }
  }

  /// [callId] picks the call (call waiting); nil = the active call.
  /// [reason] other than `local` reports the end to CallKit with that reason
  /// instead of a user hang-up.
  private func endCurrentCall(callId: String?, reason: String, result: @escaping FlutterResult) {
    let target: UUID?
    if let callId, !callId.isEmpty {
      target = callIdByUUID.first(where: { $0.value == callId })?.key
    } else {
      target = activeCallUUID
    }
    guard let uuid = target else {
      result(nil)
      return
    }
    if uuid == activeCallUUID || uuid == ringingIncomingUUID || uuid == outgoingCallUUID {
      cancelScheduledHangup()
    }
    if let cxReason = Self.endedReason(from: reason) {
      reportCallEnded(uuid: uuid, reason: cxReason, reasonName: reason)
      result(nil)
      return
    }
    endCall(uuid: uuid) {
      result(nil)
    }
  }

  private func setMute(_ isMuted: Bool, result: @escaping FlutterResult) {
    guard let uuid = activeCallUUID else {
      result(nil)
      return
    }
    if isSimulatorEnvironment() {
      _ = uuid
      sendEvent(type: "muteUpdated", payload: ["isMuted": isMuted, "callId": activeCallId as Any])
      result(nil)
      return
    }
    let action = CXSetMutedCallAction(call: uuid, muted: isMuted)
    let transaction = CXTransaction(action: action)
    callController.request(transaction) { error in
      if let error {
        result(FlutterError(code: "callkit_error", message: error.localizedDescription, details: nil))
        return
      }
      result(nil)
    }
  }

  private func setSpeaker(_ isSpeakerOn: Bool, result: @escaping FlutterResult) {
    IsometrikVoipAudioCoordinator.shared.setPreferSpeaker(isSpeakerOn)
    sendEvent(type: "speakerUpdated", payload: ["isSpeakerOn": isSpeakerOn, "callId": activeCallId as Any])
    result(nil)
  }

  /// Matches Dart [IsometrikMeeting.indicatesVideoCall] / VoIP JSON variants.
  private static func payloadIndicatesVideo(_ payload: [String: Any]) -> Bool {
    if let v = payload["hasVideo"] as? Bool, v { return true }
    if let v = payload["has_video"] as? Bool, v { return true }
    if let v = payload["isVideo"] as? Bool, v { return true }
    if let v = payload["is_video"] as? Bool, v { return true }
    if let v = payload["hasVideo"] as? Int, v != 0 { return true }
    if let v = payload["has_video"] as? Int, v != 0 { return true }
    if let v = payload["audioOnly"] as? Bool, !v { return true }
    if let v = payload["audioOnly"] as? Int, v == 0 { return true }
    let typeKeys = ["customType", "callType", "type"]
    for key in typeKeys {
      guard let raw = payload[key] as? String else { continue }
      let n = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        .replacingOccurrences(of: "[^a-z0-9]", with: "", options: .regularExpression)
      if n.contains("video") && !n.contains("audioonly") {
        return true
      }
    }
    return false
  }

  private func sendEvent(type: String, payload: [String: Any]) {
    let safePayload = Self.sanitizeForStandardMessageCodec(payload) as? [String: Any] ?? [:]
    let event: [String: Any] = ["type": type, "payload": safePayload]
    if let sink = eventSink {
      sink(event)
    } else {
      pendingCallEvents.append(event)
      NSLog("[ISMCall] buffered native event type=%@ (Dart EventChannel not listening yet)", type)
    }
  }

  private func flushPendingCallEvents() {
    guard let sink = eventSink, !pendingCallEvents.isEmpty else { return }
    let queued = pendingCallEvents
    pendingCallEvents.removeAll()
    for event in queued {
      sink(event)
    }
  }

  /// Flutter's `StandardMessageCodec` only accepts a narrow set of types. VoIP JSON often includes
  /// `Date`, non-string dictionary keys, or custom objects — those can **crash the engine** or drop events.
  ///
  /// **Reuse:** Any new `sendEvent` payloads should pass through this path (via `sendEvent`).
  private static func sanitizeForStandardMessageCodec(_ value: Any) -> Any {
    switch value {
    case let b as Bool:
      return b
    case let i as Int:
      return i
    case let i as Int64:
      return i
    case let d as Double:
      return d
    case let f as Float:
      return Double(f)
    case let n as NSNumber:
      return n
    case let s as String:
      return s
    case let d as Date:
      let f = ISO8601DateFormatter()
      f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
      return f.string(from: d)
    case let dict as [String: Any]:
      var out: [String: Any] = [:]
      out.reserveCapacity(dict.count)
      for (k, v) in dict {
        out[k] = sanitizeForStandardMessageCodec(v)
      }
      return out
    case let dict as [AnyHashable: Any]:
      var out: [String: Any] = [:]
      for (k, v) in dict {
        guard let ks = k as? String else { continue }
        out[ks] = sanitizeForStandardMessageCodec(v)
      }
      return out
    case let arr as [Any]:
      return arr.map { sanitizeForStandardMessageCodec($0) }
    case let arr as NSArray:
      return (0..<arr.count).map { sanitizeForStandardMessageCodec(arr.object(at: $0)) }
    case is NSNull:
      return NSNull()
    default:
      return String(describing: value)
    }
  }

  /// `PKPushPayload.dictionaryPayload` is `[AnyHashable: Any]` on some SDKs — normalize for string keys.
  private static func stringKeyedPayload(_ raw: [AnyHashable: Any]) -> [String: Any] {
    if let direct = raw as? [String: Any] { return direct }
    var out: [String: Any] = [:]
    for (k, v) in raw {
      if let ks = k as? String { out[ks] = v }
    }
    return out
  }

  /// Earliest hook: **OS invoked** our PushKit VoIP delegate — logged **before** optional
  /// `DispatchQueue.main.async` for CallKit. Persists a row with `incomingPath == pushkit_delegate_invoked`
  /// so Settings / the Dart `getIosPushKitDiagnostics` method can distinguish “no push” vs “push arrived but failed later”.
  private static func appendPushKitDelegateInvokedDiagnostic(payload: PKPushPayload) {
    let onMain = Thread.isMainThread
    let raw = payload.dictionaryPayload
    var keys = Set<String>()
    for k in raw.keys {
      if let s = k as? String { keys.insert(s) }
    }
    let sortedKeys = keys.sorted()
    let appState: String = {
      guard onMain else { return "n/a_off_main_delegate" }
      switch UIApplication.shared.applicationState {
      case .active: return "active"
      case .inactive: return "inactive"
      case .background: return "background"
      @unknown default: return "unknown"
      }
    }()
    IsometrikPushKitDiagnosticsStore.append(record: [
      "ts": IsometrikPushKitDiagnosticsStore.nowIso8601(),
      "incomingPath": "pushkit_delegate_invoked",
      "delegateOnMainThread": onMain,
      "willAsyncToMainForCallKit": !onMain,
      "appState": appState,
      "payloadTopLevelKeys": sortedKeys,
      "note":
        "OS delivered VoIP push to PKPushRegistryDelegate; handling continues on main when required for CallKit.",
    ])
  }

  /// Aligns with Dart [IsometrikMeeting.fromJson] / server VoIP payloads so CallKit shows the real caller.
  private static func resolvedVoipCallerDisplayName(from payload: [String: Any]) -> String {
    let stringKeys: [String] = [
      "callerName", "caller_name",
      "initiatorName", "initiatorUserName", "createdByName",
      "senderName",
      "name", "displayName", "display_name",
      "userName", "username", "memberName",
      "title", "label",
    ]
    for key in stringKeys {
      if let s = payload[key] as? String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
      }
    }
    if let user = payload["user"] as? [String: Any] {
      let nestedKeys = ["userName", "name", "displayName", "callerName"]
      for key in nestedKeys {
        if let s = user[key] as? String {
          let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
          if !t.isEmpty { return t }
        }
      }
    }
    var initiatorCandidates = Set<String>()
    for key in ["initiatorIdentifier", "initiatorId", "callerId", "senderId", "userId", "createdBy"] {
      if let s = payload[key] as? String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { initiatorCandidates.insert(t) }
      }
    }
    if let members = payload["members"] as? [[String: Any]] {
      func name(from m: [String: Any]) -> String {
        (m["memberName"] as? String)?
          .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      }
      if !initiatorCandidates.isEmpty {
        for m in members {
          let mid = (m["memberId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
          let mIdent = (m["memberIdentifier"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
          let n = name(from: m)
          if n.isEmpty { continue }
          if (!mid.isEmpty && initiatorCandidates.contains(mid))
            || (!mIdent.isEmpty && initiatorCandidates.contains(mIdent))
          {
            return n
          }
        }
      }
      for m in members {
        let n = name(from: m)
        if !n.isEmpty { return n }
      }
    }
    return "Incoming Call"
  }

  /// Last-resort timeout only if `reportNewIncomingCall` never runs its completion (should be rare).
  /// Must be long enough not to beat CallKit on a slow / locked-device cold start.
  private static let voipPushKitCompletionFallbackSeconds: TimeInterval = 5.0

  /// PushKit: Apple requires `completion` to be called exactly once per VoIP push after handling.
  /// We complete immediately after CallKit’s `reportNewIncomingCall` callback (not after Flutter events).
  private func handleIncomingVoipPush(
    payload: PKPushPayload,
    pushCompletion: @escaping () -> Void
  ) {
    let payloadData = Self.stringKeyedPayload(payload.dictionaryPayload)
    let pushReceivedMono = CFAbsoluteTimeGetCurrent()
    #if DEBUG
    // Full VoIP payload (debug builds only — it carries the rtcToken).
    if let safe = Self.sanitizeForStandardMessageCodec(payloadData) as? [String: Any],
      JSONSerialization.isValidJSONObject(safe),
      let data = try? JSONSerialization.data(withJSONObject: safe, options: [.sortedKeys]),
      let json = String(data: data, encoding: .utf8)
    {
      NSLog("[ISMCall] VoIP push payload=%@", json)
    } else {
      NSLog("[ISMCall] VoIP push payload keys=%@", Array(payloadData.keys).joined(separator: ","))
    }
    #endif
    let traceCallId =
      payloadData["callId"] as? String ?? payloadData["meetingId"] as? String ?? "?"
    let appStateLabel: String = {
      switch UIApplication.shared.applicationState {
      case .active: return "active"
      case .inactive: return "inactive"
      case .background: return "background"
      @unknown default: return "unknown"
      }
    }()
    NSLog(
      "[ISMCall] VoIP push handling on main=%@ callId=%@ appState=%@",
      Thread.isMainThread ? "yes" : "no",
      traceCallId,
      appStateLabel
    )

    var voipPushCompletionTimeout: DispatchWorkItem?
    var completed = false
    let completeVoipPushOnce: () -> Void = {
      if completed { return }
      completed = true
      voipPushCompletionTimeout?.cancel()
      voipPushCompletionTimeout = nil
      let elapsed = CFAbsoluteTimeGetCurrent() - pushReceivedMono
      NSLog("[ISMCall] VoIP PushKit completion() after %.4fs (must be once)", elapsed)
      pushCompletion()
    }

    let timeout = DispatchWorkItem {
      NSLog(
        "[ISMCall] VoIP PushKit completion FALLBACK — reportNewIncomingCall did not complete within %.0fs (complete anyway so iOS does not hang)",
        Self.voipPushKitCompletionFallbackSeconds
      )
      IsometrikPushKitDiagnosticsStore.append(record: [
        "ts": IsometrikPushKitDiagnosticsStore.nowIso8601(),
        "incomingPath": "pushkit_completion_timeout",
        "appState": appStateLabel,
        "traceCallIdHint": traceCallId,
        "callKitOk": false,
        "note":
          "Invoked PushKit completion() after \(Self.voipPushKitCompletionFallbackSeconds)s without CallKit callback — investigate main-thread contention or CallKit deadlock.",
      ])
      completeVoipPushOnce()
    }
    voipPushCompletionTimeout = timeout
    DispatchQueue.main.asyncAfter(
      deadline: .now() + Self.voipPushKitCompletionFallbackSeconds,
      execute: timeout
    )

    // Group call → group name on CallKit (iOS draws "<App> Audio/Video" above it).
    let callerName: String = Self.voipGroupTitle(from: payloadData)
      ?? Self.resolvedVoipCallerDisplayName(from: payloadData)

    let explicitCallId: String? = {
      func nonEmpty(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else {
          return nil
        }
        return t
      }
      func stringFrom(_ v: Any?) -> String? {
        guard let v else { return nil }
        if let s = v as? String { return nonEmpty(s) }
        if let n = v as? NSNumber { return nonEmpty("\(n)") }
        if let i = v as? Int { return nonEmpty("\(i)") }
        if let i = v as? Int64 { return nonEmpty("\(i)") }
        return nil
      }
      for key in ["callId", "call_id", "meetingId"] {
        if let s = stringFrom(payloadData[key]) { return s }
      }
      return nil
    }()
    let usedFallbackCallId = explicitCallId == nil
    let callId = explicitCallId ?? UUID().uuidString

    let hasVideo = Self.payloadIndicatesVideo(payloadData)

    // Call waiting: the call in progress keeps its own media type.
    if callObserver.calls.allSatisfy({ $0.hasEnded }) {
      activeCallHasVideo = hasVideo
    }

    if isSimulatorEnvironment() {
      completeVoipPushOnce()
      sendEvent(type: "incomingVoipPush", payload: ["payload": payloadData])
      IsometrikPushKitDiagnosticsStore.append(record: Self.makeVoipDiagRecord(
        incomingPath: "pushkit_simulator",
        payloadData: payloadData,
        appStateLabel: appStateLabel,
        callId: callId,
        callerName: callerName,
        hasVideo: hasVideo,
        usedFallbackCallId: usedFallbackCallId,
        nonEndedCxCallCount: 0,
        tookActivePointer: false,
        callKitOk: true,
        callKitError: nil,
        pushCompletionElapsedSec: CFAbsoluteTimeGetCurrent() - pushReceivedMono,
        extra: ["note": "CallKit/PushKit skipped on Simulator"]
      ))
      return
    }

    let nonEndedCxCallCount = callObserver.calls.filter { !$0.hasEnded }.count
    /// When another CallKit call is already present (ringing or connected), do not move the
    /// “active” pointer — call-waiting uses [CXAnswerCallAction] to repoint [activeCallUUID].
    let shouldTakeActiveSlot = nonEndedCxCallCount == 0

    let uuid = UUID()
    let update = CXCallUpdate()
    update.remoteHandle = CXHandle(type: .generic, value: callerName)
    update.hasVideo = hasVideo
    update.localizedCallerName = callerName

    callIdByUUID[uuid] = callId

    let reportStart = CFAbsoluteTimeGetCurrent()
    provider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
      let reportElapsed = CFAbsoluteTimeGetCurrent() - reportStart
      NSLog("[ISMCall] reportNewIncomingCall finished in %.4fs", reportElapsed)
      guard let self else {
        completeVoipPushOnce()
        return
      }
      if let error {
        NSLog("[ISMCall] CallKit rejected VoIP incoming call: \(error.localizedDescription)")
        self.callIdByUUID[uuid] = nil
        if self.activeCallUUID == uuid {
          self.activeCallUUID = nil
          self.activeCallId = nil
        }
        completeVoipPushOnce()
        IsometrikPushKitDiagnosticsStore.append(record: Self.makeVoipDiagRecord(
          incomingPath: "pushkit",
          payloadData: payloadData,
          appStateLabel: appStateLabel,
          callId: callId,
          callerName: callerName,
          hasVideo: hasVideo,
          usedFallbackCallId: usedFallbackCallId,
          nonEndedCxCallCount: nonEndedCxCallCount,
          tookActivePointer: false,
          callKitOk: false,
          callKitError: error.localizedDescription,
          pushCompletionElapsedSec: CFAbsoluteTimeGetCurrent() - pushReceivedMono,
          extra: ["reportElapsedSec": reportElapsed]
        ))
        self.sendEvent(type: "incomingVoipPush", payload: [
          "payload": payloadData,
          "callId": callId,
          "callerName": callerName,
          "hasVideo": hasVideo,
          "callkitError": error.localizedDescription,
        ])
        return
      }

      if shouldTakeActiveSlot {
        self.activeCallUUID = uuid
        self.activeCallId = callId
        self.activeCallHasVideo = hasVideo
      }
      self.ringingIncomingUUID = uuid
      self.callStartedAt[uuid] = Date()
      self.incomingHasVideo[uuid] = hasVideo
      self.nativeCallKitReported = true
      self.rememberIncomingCallKitDisplayName(callerName)

      completeVoipPushOnce()
      IsometrikPushKitDiagnosticsStore.append(record: Self.makeVoipDiagRecord(
        incomingPath: "pushkit",
        payloadData: payloadData,
        appStateLabel: appStateLabel,
        callId: callId,
        callerName: callerName,
        hasVideo: hasVideo,
        usedFallbackCallId: usedFallbackCallId,
        nonEndedCxCallCount: nonEndedCxCallCount,
        tookActivePointer: shouldTakeActiveSlot,
        callKitOk: true,
        callKitError: nil,
        pushCompletionElapsedSec: CFAbsoluteTimeGetCurrent() - pushReceivedMono,
        extra: ["reportElapsedSec": reportElapsed]
      ))
      self.sendEvent(type: "incomingVoipPush", payload: [
        "payload": payloadData,
        "callId": callId,
        "callerName": callerName,
        "hasVideo": hasVideo,
        // Dart must not call `reportIncomingCall` again when this is true (avoids 2 CallKit UIs).
        "nativeCallKitReported": true,
      ])
    }
  }

  /// JSON-safe row for [IsometrikPushKitDiagnosticsStore] — **keys only** from payload to limit PII / size.
  private static func makeVoipDiagRecord(
    incomingPath: String,
    payloadData: [String: Any],
    appStateLabel: String,
    callId: String,
    callerName: String,
    hasVideo: Bool,
    usedFallbackCallId: Bool,
    nonEndedCxCallCount: Int,
    tookActivePointer: Bool,
    callKitOk: Bool,
    callKitError: String?,
    pushCompletionElapsedSec: TimeInterval,
    extra: [String: Any] = [:]
  ) -> [String: Any] {
    let sortedKeys = payloadData.keys.sorted()
    var row: [String: Any] = [
      "ts": IsometrikPushKitDiagnosticsStore.nowIso8601(),
      "incomingPath": incomingPath,
      "appState": appStateLabel,
      "callId": callId,
      "callerName": callerName,
      "hasVideo": hasVideo,
      "usedFallbackCallId": usedFallbackCallId,
      "nonEndedCxCallCount": nonEndedCxCallCount,
      "tookActivePointer": tookActivePointer,
      "callKitOk": callKitOk,
      "pushCompletionElapsedSec": pushCompletionElapsedSec,
      "payloadTopLevelKeys": sortedKeys,
    ]
    if let callKitError {
      row["callKitError"] = callKitError
    }
    if !extra.isEmpty {
      row["extra"] = sanitizeForStandardMessageCodec(extra) as? [String: Any] ?? [:]
    }
    return row
  }

}

extension IsometrikFlutterCallPlugin: PKPushRegistryDelegate {
  public func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
    guard type == .voIP else { return }
    let token = pushCredentials.token.map { String(format: "%02.2hhx", $0) }.joined()
    lastPushKitVoipTokenHex = token
    sendEvent(type: "voipTokenUpdated", payload: [
      "token": token,
      "userId": userId as Any,
      "hasSession": userToken != nil,
    ])
  }

  public func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
    guard type == .voIP else { return }
    lastPushKitVoipTokenHex = nil
    sendEvent(type: "voipTokenInvalidated", payload: [:])
  }

  public func pushRegistry(
    _ registry: PKPushRegistry,
    didReceiveIncomingPushWith payload: PKPushPayload,
    for type: PKPushType,
    completion: @escaping () -> Void
  ) {
    guard type == .voIP else {
      completion()
      return
    }
    Self.appendPushKitDelegateInvokedDiagnostic(payload: payload)
    // CallKit must run on the main queue. Funnel here so PushKit always reaches `handleIncomingVoipPush`
    // on main (background / locked wake may call the delegate off-main depending on OS behavior).
    let run: () -> Void = { [weak self] in
      guard let self else {
        NSLog("[ISMCall] VoIP push: plugin deallocated before handling — completing PushKit to satisfy API contract")
        completion()
        return
      }
      self.handleIncomingVoipPush(payload: payload, pushCompletion: completion)
    }
    if Thread.isMainThread {
      run()
    } else {
      NSLog("[ISMCall] VoIP push: delegate off main — async to main for CallKit")
      DispatchQueue.main.async(execute: run)
    }
  }
}

extension IsometrikFlutterCallPlugin: CXProviderDelegate {
  public func providerDidReset(_ provider: CXProvider) {
    IsometrikVoipAudioCoordinator.shared.endCall()
    nativeCallKitReported = false
    callIdByUUID.removeAll()
    activeCallUUID = nil
    activeCallId = nil
    outgoingCallUUID = nil
    ringingIncomingUUID = nil
    callStartedAt.removeAll()
    callConnectedAt.removeAll()
    outgoingCallUUIDs.removeAll()
    incomingHasVideo.removeAll()
    activeCallHasVideo = false
    lastCallKitIncomingDisplayName = nil
    IsometrikCallTonePlayer.shared.stop(restoreSession: true)
    sendEvent(type: "providerReset", payload: [:])
  }

  public func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
    let answeredCallId = callIdForAction(uuid: action.callUUID)
    activeCallUUID = action.callUUID
    activeCallId = answeredCallId
    if let video = incomingHasVideo.removeValue(forKey: action.callUUID) {
      activeCallHasVideo = video
    }
    if ringingIncomingUUID == action.callUUID { ringingIncomingUUID = nil }
    callConnectedAt[action.callUUID] = Date()
    recordCallEvent("answered", uuid: action.callUUID, extra: ["hasVideo": activeCallHasVideo])
    sendEvent(type: "callAnswered", payload: [
      "callId": answeredCallId as Any,
      "hasVideo": activeCallHasVideo,
      "callerName": lastCallKitIncomingDisplayName as Any,
    ])
    action.fulfill()
    IsometrikVoipAudioCoordinator.shared.refresh(
      hasVideo: activeCallHasVideo,
      preferSpeaker: activeCallHasVideo,
      hardReset: false
    )
  }

  /// Hang-up / decline from the CallKit UI, or a local end requested by Dart.
  public func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
    let uuid = action.callUUID
    // Ending a waiting call must not tear down the call in progress.
    if activeCallUUID == uuid {
      IsometrikVoipAudioCoordinator.shared.endCall()
    }
    let endedCallId = callIdForAction(uuid: uuid)
    recordCallEnded(uuid: uuid, reasonName: "local")
    clearCallState(uuid: uuid)
    incomingHasVideo[uuid] = nil
    sendEvent(type: "callEnded", payload: ["callId": endedCallId as Any, "reason": "local"])
    action.fulfill()
  }

  public func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
    let connectingCallId = callIdForAction(uuid: action.callUUID)
    sendEvent(type: "callConnecting", payload: ["callId": connectingCallId as Any])
    action.fulfill()
  }

  public func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
    let mutedCallId = callIdForAction(uuid: action.callUUID)
    let resolvedCallId = mutedCallId ?? activeCallId
    sendEvent(type: "muteUpdated", payload: [
      "isMuted": action.isMuted,
      "callId": resolvedCallId as Any,
    ])
    action.fulfill()
  }

  /// WebRTC/LiveKit must be told when CallKit activates the shared `AVAudioSession` (answer from lock
  /// screen / background); otherwise capture and playback often stay silent.
  public func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
    let rtc = RTCAudioSession.sharedInstance()
    rtc.audioSessionDidActivate(audioSession)
    rtc.isAudioEnabled = true
    // Native watchdog + stable RTC configure — does not depend on Flutter `Future.delayed`.
    IsometrikVoipAudioCoordinator.shared.beginCall(
      hasVideo: activeCallHasVideo,
      preferSpeaker: activeCallHasVideo
    )
    sendEvent(type: "callAudioSessionActivated", payload: [
      "reason": "callKit",
    ])
    // A ringback requested before activation starts now.
    IsometrikCallTonePlayer.shared.callKitAudioDidActivate()
  }

  public func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
    IsometrikCallTonePlayer.shared.callKitAudioDidDeactivate()
    RTCAudioSession.sharedInstance().audioSessionDidDeactivate(audioSession)
  }
}
