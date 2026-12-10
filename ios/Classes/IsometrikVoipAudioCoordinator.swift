import AVFAudio
import Foundation
import UIKit
import WebRTC

// MARK: - Native VoIP audio (CallKit + WebRTC / LiveKit)
//
// **Why this exists:** Flutter timers are unreliable when backgrounded / locked. Native code handles
// CallKit `didActivate` and pre-LiveKit wake; after LiveKit connects, call [handoffToLiveKit] so we do
// not fight LiveKit's own `RTCAudioSession` configuration (causes 500ms–1500ms glitches on audio calls).
//
// **Reuse:** `iosBeginVoipCallAudio` / `iosRefreshVoipCallAudio` / `iosHandoffVoipCallAudioToLiveKit` /
// `iosEndVoipCallAudio` via `IsometrikFlutterCallPlugin`.

final class IsometrikVoipAudioCoordinator {
  static let shared = IsometrikVoipAudioCoordinator()

  private var watchdogTimer: Timer?
  private var watchdogTicks: Int = 0
  private var hasVideo: Bool = false
  /// `false` = earpiece/receiver (default for audio calls). `true` = loudspeaker (typical for video).
  private var preferSpeaker: Bool = false
  /// Input port the user picked from the route menu (receiver = built-in mic, BT / wired / car port).
  /// `nil` = let iOS choose (newest connected device wins).
  private var preferredInputUid: String?
  private var sessionArmed: Bool = false
  /// After LiveKit connects, only speaker route overrides are allowed — no category/mode churn.
  private var liveKitHandoff: Bool = false

  /// Plugin sets this so the watchdog stops when CallKit has no active call UUID.
  var isCallKitCallActive: (() -> Bool)?

  private init() {}

  // MARK: - Public API

  func beginCall(hasVideo: Bool, preferSpeaker: Bool) {
    if liveKitHandoff { return }
    self.hasVideo = hasVideo
    self.preferSpeaker = preferSpeaker
    guard !sessionArmed else { return }
    sessionArmed = true
    applyStableConfiguration(reason: "begin")
    // Audio: never poll — LiveKit + CallKit manage the session once connected.
    // Video: short burst only until handoff (background / locked wake).
    if hasVideo {
      startWatchdog()
    }
  }

  /// Idempotent session tune-up before LiveKit handoff. `hardReset` = one interruption cycle (video only).
  func refresh(hasVideo: Bool, preferSpeaker: Bool, hardReset: Bool) {
    self.hasVideo = hasVideo
    self.preferSpeaker = preferSpeaker
    sessionArmed = true
    if liveKitHandoff {
      applyOutputRouteOnly(reason: "refresh-handoff")
      return
    }
    if hardReset {
      guard hasVideo else {
        applyStableConfiguration(reason: "refresh-no-hardReset-audio")
        return
      }
      applyInterruptionRecoveryCycle(reason: "hardReset")
    } else {
      applyStableConfiguration(reason: "refresh")
    }
  }

  /// Dart calls after `Room.connect` / publish — stops watchdog and category/mode overrides.
  func handoffToLiveKit() {
    liveKitHandoff = true
    stopWatchdog()
    NSLog("[ISMCall][Audio] handoff to LiveKit (no more category/mode overrides)")
  }

  func endCall() {
    sessionArmed = false
    preferredInputUid = nil
    liveKitHandoff = false
    watchdogTicks = 0
    stopWatchdog()
  }

  /// User / Dart toggled speaker vs earpiece — route only (safe after LiveKit handoff).
  func setPreferSpeaker(_ enabled: Bool) {
    preferSpeaker = enabled
    applyOutputRouteOnly(reason: "setPreferSpeaker")
  }

  // MARK: - Audio route picker

  static let speakerRouteId = "speaker"
  static let receiverRouteId = "receiver"

  /// Outputs the call can use right now, for the in-call route menu.
  /// Each entry: `id`, `name`, `type` (receiver|speaker|bluetooth|wired|car|airplay), `selected`.
  func availableAudioRoutes() -> [[String: Any]] {
    let session = AVAudioSession.sharedInstance()
    let outputs = session.currentRoute.outputs
    let inputs = session.availableInputs ?? []
    var routes: [[String: Any]] = []
    var seenNames = Set<String>()

    // Wired headphones replace the earpiece on iOS — no receiver option then.
    let hasWired =
      inputs.contains { $0.portType == .headsetMic }
      || outputs.contains { $0.portType == .headphones }
    if UIDevice.current.userInterfaceIdiom == .phone && !hasWired {
      routes.append([
        "id": Self.receiverRouteId,
        "name": UIDevice.current.model,
        "type": "receiver",
        "selected": outputs.contains { $0.portType == .builtInReceiver },
      ])
    }
    routes.append([
      "id": Self.speakerRouteId,
      "name": "Speaker",
      "type": "speaker",
      "selected": outputs.contains { $0.portType == .builtInSpeaker },
    ])

    for port in inputs {
      guard let type = Self.routeType(for: port.portType) else { continue }
      seenNames.insert(port.portName)
      let selected = outputs.contains {
        $0.uid == port.uid
          || ($0.portName == port.portName && Self.routeType(for: $0.portType) != nil)
      }
      routes.append([
        "id": port.uid,
        "name": port.portName,
        "type": type,
        "selected": selected,
      ])
    }
    // Output-only devices (A2DP speakers, AirPlay, headphones without mic).
    for port in outputs {
      guard let type = Self.routeType(for: port.portType),
        !seenNames.contains(port.portName)
      else { continue }
      seenNames.insert(port.portName)
      routes.append([
        "id": port.uid,
        "name": port.portName,
        "type": type,
        "selected": true,
      ])
    }
    return routes
  }

  /// Switches call audio to the route [id] from [availableAudioRoutes]. Returns `false` when the
  /// route no longer exists.
  @discardableResult
  func selectAudioRoute(id: String) -> Bool {
    let session = AVAudioSession.sharedInstance()
    switch id {
    case Self.speakerRouteId:
      preferSpeaker = true
      preferredInputUid = nil
    case Self.receiverRouteId:
      preferSpeaker = false
      preferredInputUid = (session.availableInputs ?? [])
        .first { $0.portType == .builtInMic }?.uid
    default:
      let inputs = session.availableInputs ?? []
      let isInput = inputs.contains { $0.uid == id }
      let isOutput = session.currentRoute.outputs.contains { $0.uid == id }
      guard isInput || isOutput else { return false }
      preferSpeaker = false
      // Output-only device: clear our preference so iOS routes to it.
      preferredInputUid = isInput ? id : nil
    }
    applyOutputRouteOnly(reason: "selectAudioRoute(\(id))")
    return true
  }

  /// Route type for external devices; `nil` for the phone's own earpiece / speaker / mic.
  private static func routeType(for portType: AVAudioSession.Port) -> String? {
    switch portType {
    case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE:
      return "bluetooth"
    case .headphones, .headsetMic, .usbAudio, .lineOut:
      return "wired"
    case .carAudio:
      return "car"
    case .airPlay, .HDMI:
      return "airplay"
    default:
      return nil
    }
  }

  /// Whether playback is on the built-in loudspeaker (vs receiver / BT / wired headset).
  func isBuiltInSpeakerActive() -> Bool {
    AVAudioSession.sharedInstance().currentRoute.outputs.contains {
      $0.portType == .builtInSpeaker
    }
  }

  // MARK: - Configuration

  private func categoryOptions() -> AVAudioSession.CategoryOptions {
    // Do **not** use `.defaultToSpeaker` — it prevents toggling to earpiece/headset.
    [
      .allowBluetooth,
      .allowBluetoothA2DP,
      .allowAirPlay,
    ]
  }

  private func applyStableConfiguration(reason: String) {
    if liveKitHandoff {
      applyOutputRouteOnly(reason: "\(reason)-handoff")
      return
    }

    let session = AVAudioSession.sharedInstance()
    let mode: AVAudioSession.Mode = hasVideo ? .videoChat : .voiceChat
    let options = categoryOptions()

    if reason == "watchdog", !needsSessionReconfiguration(session: session, mode: mode) {
      return
    }

    let rtc = RTCAudioSession.sharedInstance()
    rtc.lockForConfiguration()
    defer { rtc.unlockForConfiguration() }

    do {
      try rtc.setCategory(.playAndRecord, mode: mode, options: options)
      try rtc.setActive(true)
      rtc.audioSessionDidActivate(session)
      rtc.isAudioEnabled = true
      try applyOutputRoute(on: session)
      NSLog(
        "[ISMCall][Audio] stable \(reason) mode=\(mode.rawValue) speaker=\(preferSpeaker)"
      )
    } catch {
      NSLog("[ISMCall][Audio] stable \(reason) failed: \(error.localizedDescription)")
    }
  }

  private func applyOutputRouteOnly(reason: String) {
    let session = AVAudioSession.sharedInstance()
    do {
      try applyOutputRoute(on: session)
      NSLog("[ISMCall][Audio] route-only \(reason) speaker=\(preferSpeaker)")
    } catch {
      NSLog("[ISMCall][Audio] route-only \(reason) failed: \(error.localizedDescription)")
    }
  }

  private func needsSessionReconfiguration(session: AVAudioSession, mode: AVAudioSession.Mode) -> Bool {
    if session.category != .playAndRecord { return true }
    if session.mode != mode { return true }
    let rtc = RTCAudioSession.sharedInstance()
    if !rtc.isAudioEnabled { return true }
    return false
  }

  private func applyOutputRoute(on session: AVAudioSession) throws {
    if preferSpeaker {
      try session.overrideOutputAudioPort(.speaker)
      return
    }
    try session.overrideOutputAudioPort(.none)
    guard let uid = preferredInputUid else { return }
    if let port = (session.availableInputs ?? []).first(where: { $0.uid == uid }) {
      if session.preferredInput?.uid != uid {
        try session.setPreferredInput(port)
      }
    } else {
      // Device went away — fall back to iOS's default choice.
      preferredInputUid = nil
      try session.setPreferredInput(nil)
    }
  }

  // MARK: - Hard reset (video only, once before LiveKit handoff)

  private func applyInterruptionRecoveryCycle(reason: String) {
    let session = AVAudioSession.sharedInstance()
    NSLog("[ISMCall][Audio] interruption cycle \(reason)")

    NotificationCenter.default.post(
      name: AVAudioSession.interruptionNotification,
      object: session,
      userInfo: [
        AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
      ]
    )

    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
      guard let self else { return }
      self.applyStableConfiguration(reason: "\(reason)-ended")

      var endedInfo: [AnyHashable: Any] = [
        AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
      ]
      endedInfo[AVAudioSessionInterruptionOptionKey] =
        AVAudioSession.InterruptionOptions.shouldResume.rawValue
      NotificationCenter.default.post(
        name: AVAudioSession.interruptionNotification,
        object: session,
        userInfo: endedInfo
      )
    }
  }

  // MARK: - Watchdog (video only, pre-handoff, sparse + idempotent)

  private func startWatchdog() {
    stopWatchdog()
    watchdogTicks = 0
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let timer = Timer(timeInterval: 4.0, repeats: true) { [weak self] _ in
        guard let self else { return }
        if self.liveKitHandoff || !self.hasVideo {
          self.stopWatchdog()
          return
        }
        guard self.sessionArmed else {
          self.stopWatchdog()
          return
        }
        let callActive = self.isCallKitCallActive?() ?? false
        if !callActive {
          self.stopWatchdog()
          return
        }
        self.watchdogTicks += 1
        if self.watchdogTicks > 6 {
          self.stopWatchdog()
          NSLog("[ISMCall][Audio] watchdog stopped (max ticks)")
          return
        }
        self.applyStableConfiguration(reason: "watchdog")
      }
      self.watchdogTimer = timer
      RunLoop.main.add(timer, forMode: .common)
      NSLog("[ISMCall][Audio] video watchdog started (4s, max 6)")
    }
  }

  private func stopWatchdog() {
    watchdogTimer?.invalidate()
    watchdogTimer = nil
  }
}
