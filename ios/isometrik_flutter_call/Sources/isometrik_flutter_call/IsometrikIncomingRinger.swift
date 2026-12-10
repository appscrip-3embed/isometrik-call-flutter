import AVFAudio
import AudioToolbox
import Foundation

/// Ringtone + repeating vibration for the in-app incoming screen (iOS with
/// `usePushKit: false`, so CallKit does not ring for us).
///
/// Behaves like the system phone ringer:
/// - Ring/Silent switch on ring → looping ringtone + vibration.
/// - Silent switch on → vibration only (`.soloAmbient` is muted by the switch).
/// - Already in a call (call waiting) → vibration only; the active call owns
///   the audio session, so it is never touched.
///
/// The previous audio session category is restored on [stop] so LiveKit /
/// WebRTC configure the session from a known state after Accept.
final class IsometrikIncomingRinger {
  static let shared = IsometrikIncomingRinger()

  private var player: AVAudioPlayer?
  private var vibrationTimer: Timer?
  private var savedCategory: AVAudioSession.Category?
  private var savedMode: AVAudioSession.Mode = .default
  private var savedOptions: AVAudioSession.CategoryOptions = []

  private init() {}

  var isRinging: Bool { vibrationTimer != nil }

  func start(inCall: Bool) {
    stop()
    vibrate()
    vibrationTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
      self?.vibrate()
    }
    if !inCall { startTone() }
  }

  func stop() {
    vibrationTimer?.invalidate()
    vibrationTimer = nil
    guard let player = player else { return }
    player.stop()
    self.player = nil
    restoreSession()
  }

  private func vibrate() {
    AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
  }

  private func startTone() {
    guard let url = Self.ringtoneURL() else {
      NSLog("[IsometrikIncomingRinger] ringtone resource missing — vibrate only")
      return
    }
    let session = AVAudioSession.sharedInstance()
    savedCategory = session.category
    savedMode = session.mode
    savedOptions = session.categoryOptions
    do {
      // Honors the Ring/Silent switch and pauses other audio, like a ringing phone.
      try session.setCategory(.soloAmbient, mode: .default, options: [])
      try session.setActive(true)
      let p = try AVAudioPlayer(contentsOf: url)
      p.numberOfLoops = -1
      p.volume = 1.0
      p.prepareToPlay()
      p.play()
      player = p
    } catch {
      NSLog("[IsometrikIncomingRinger] ringtone failed: \(error)")
      player = nil
      restoreSession()
    }
  }

  private func restoreSession() {
    guard let category = savedCategory else { return }
    savedCategory = nil
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(category, mode: savedMode, options: savedOptions)
      // Let music the ringtone paused resume.
      try session.setActive(false, options: .notifyOthersOnDeactivation)
    } catch {
      NSLog("[IsometrikIncomingRinger] restore session failed: \(error)")
    }
  }

  /// The ringtone ships in the Swift package's resource bundle, or with
  /// CocoaPods in the `isometrik_flutter_call_sounds` bundle (see podspec).
  /// Works for static and dynamic framework linkage.
  private static func ringtoneURL() -> URL? {
    #if SWIFT_PACKAGE
      if let url = Bundle.module.url(forResource: "isometrik_ringtone", withExtension: "m4a") {
        return url
      }
    #endif
    let candidates = [Bundle(for: IsometrikIncomingRinger.self), Bundle.main]
    for base in candidates {
      if let bundleURL = base.url(forResource: "isometrik_flutter_call_sounds", withExtension: "bundle"),
        let bundle = Bundle(url: bundleURL),
        let url = bundle.url(forResource: "isometrik_ringtone", withExtension: "m4a")
      {
        return url
      }
      if let url = base.url(forResource: "isometrik_ringtone", withExtension: "m4a") {
        return url
      }
    }
    return nil
  }
}
