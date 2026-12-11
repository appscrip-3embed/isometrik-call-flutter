import AVFAudio
import Foundation

/// Caller-side ringback: a looping tone while an outgoing call is calling /
/// ringing, stopped when the callee picks up or the call ends.
///
/// CallKit owns the audio session for the outgoing call: `CXStartCallAction`
/// → `provider(_:didActivate:)` → [IsometrikVoipAudioCoordinator.beginCall]
/// configures `.playAndRecord` (earpiece for audio, speaker for video). This
/// player never changes category or activation; it plays on that session, so
/// it follows the call's route and the speaker toggle. When Dart asks to start
/// before CallKit activates the session, playback waits for
/// [audioSessionActivated].
///
/// Simulator (no CallKit): the coordinator arms the session itself.
final class IsometrikOutgoingRingback {
  static let shared = IsometrikOutgoingRingback()

  private var player: AVAudioPlayer?
  /// Dart asked to ring; waiting for CallKit to activate the session.
  private var pending = false
  /// CallKit `didActivate` without a matching `didDeactivate` yet.
  private var callKitSessionActive = false

  private init() {}

  func start(hasVideo: Bool, usesCallKit: Bool) {
    stop()
    if usesCallKit && !callKitSessionActive {
      pending = true
      return
    }
    if !usesCallKit {
      IsometrikVoipAudioCoordinator.shared.beginCall(
        hasVideo: hasVideo,
        preferSpeaker: hasVideo
      )
    }
    play()
  }

  func stop() {
    pending = false
    guard let player = player else { return }
    player.stop()
    self.player = nil
  }

  /// From `provider(_:didActivate:)`, after the coordinator configured the session.
  func audioSessionActivated() {
    callKitSessionActive = true
    guard pending else { return }
    pending = false
    play()
  }

  /// From `provider(_:didDeactivate:)`.
  func audioSessionDeactivated() {
    callKitSessionActive = false
    stop()
  }

  private func play() {
    guard let url = Self.ringbackURL() else {
      NSLog("[IsometrikOutgoingRingback] ringback resource missing")
      return
    }
    do {
      let p = try AVAudioPlayer(contentsOf: url)
      p.numberOfLoops = -1
      p.volume = 1.0
      p.prepareToPlay()
      p.play()
      player = p
    } catch {
      NSLog("[IsometrikOutgoingRingback] ringback failed: \(error)")
      player = nil
    }
  }

  /// `Assets/*.m4a` ships in the `isometrik_flutter_call_sounds` resource bundle
  /// (see podspec). Works for static and dynamic framework linkage.
  private static func ringbackURL() -> URL? {
    let candidates = [Bundle(for: IsometrikOutgoingRingback.self), Bundle.main]
    for base in candidates {
      if let bundleURL = base.url(forResource: "isometrik_flutter_call_sounds", withExtension: "bundle"),
        let bundle = Bundle(url: bundleURL),
        let url = bundle.url(forResource: "isometrik_ringback", withExtension: "m4a")
      {
        return url
      }
      if let url = base.url(forResource: "isometrik_ringback", withExtension: "m4a") {
        return url
      }
    }
    return nil
  }
}
