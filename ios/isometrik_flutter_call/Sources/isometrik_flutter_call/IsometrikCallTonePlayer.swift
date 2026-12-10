import AVFAudio
import Foundation

/// Call progress tones for the caller: ringback while the other phone rings,
/// busy when the call is declined, and a short tone when the other side
/// hangs up.
///
/// Tones are synthesized (no audio assets) as 16-bit PCM WAV in memory.
///
/// **Audio session:** during a CallKit call the tone plays on the session
/// CallKit activated (a ringback requested before activation waits for
/// `callKitAudioDidActivate`). Without an active CallKit session the player
/// configures a voice-chat session itself and restores the previous category
/// when it stops, so LiveKit / WebRTC start from a known state.
final class IsometrikCallTonePlayer: NSObject, AVAudioPlayerDelegate {
  static let shared = IsometrikCallTonePlayer()

  enum Tone: String {
    case ringback
    case busy
    case ended
  }

  private var player: AVAudioPlayer?
  private var pending: (tone: Tone, speaker: Bool)?
  private var callKitAudioActive = false
  private var savedCategory: AVAudioSession.Category?
  private var savedMode: AVAudioSession.Mode = .default
  private var savedOptions: AVAudioSession.CategoryOptions = []
  private var cache: [Tone: Data] = [:]

  private override init() {}

  // MARK: CallKit audio session hooks

  func callKitAudioDidActivate() {
    callKitAudioActive = true
    if let pending {
      self.pending = nil
      play(pending.tone, speaker: pending.speaker, callKitCallActive: true)
    }
  }

  func callKitAudioDidDeactivate() {
    callKitAudioActive = false
  }

  // MARK: Playback

  /// - Parameter callKitCallActive: a CallKit call exists. Its audio session
  ///   may not be active yet; a ringback then waits for activation.
  func play(_ tone: Tone, speaker: Bool, callKitCallActive: Bool) {
    stopPlayer()
    pending = nil
    if callKitCallActive && !callKitAudioActive && tone == .ringback {
      pending = (tone, speaker)
      return
    }
    let session = AVAudioSession.sharedInstance()
    if !(callKitCallActive && callKitAudioActive) {
      configureOwnSession(session, speaker: speaker)
    }
    do {
      let p = try AVAudioPlayer(data: data(for: tone), fileTypeHint: "com.microsoft.waveform-audio")
      p.delegate = self
      p.numberOfLoops = tone == .ringback ? -1 : 0
      p.volume = 0.8
      p.prepareToPlay()
      p.play()
      player = p
    } catch {
      NSLog("[ISMCall] call tone \(tone.rawValue) failed: \(error)")
      restoreSession()
    }
  }

  /// - Parameter restoreSession: put back the category saved before the
  ///   player configured its own session (no effect on CallKit's session).
  func stop(restoreSession shouldRestore: Bool) {
    pending = nil
    stopPlayer()
    if shouldRestore { restoreSession() }
  }

  func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    guard player === self.player else { return }
    self.player = nil
    restoreSession()
  }

  private func stopPlayer() {
    player?.stop()
    player = nil
  }

  private func configureOwnSession(_ session: AVAudioSession, speaker: Bool) {
    if savedCategory == nil {
      savedCategory = session.category
      savedMode = session.mode
      savedOptions = session.categoryOptions
    }
    do {
      var options: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP]
      #if compiler(>=6.2)
        options.insert(.allowBluetoothHFP)
      #else
        options.insert(.allowBluetooth)
      #endif
      if speaker { options.insert(.defaultToSpeaker) }
      try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
      try session.setActive(true)
    } catch {
      NSLog("[ISMCall] call tone session failed: \(error)")
    }
  }

  private func restoreSession() {
    guard let category = savedCategory else { return }
    savedCategory = nil
    // CallKit owns the session while a call is live.
    if callKitAudioActive { return }
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(category, mode: savedMode, options: savedOptions)
      try session.setActive(false, options: .notifyOthersOnDeactivation)
    } catch {
      NSLog("[ISMCall] call tone restore failed: \(error)")
    }
  }

  // MARK: Synthesis

  private static let sampleRate = 16_000

  private func data(for tone: Tone) -> Data {
    if let cached = cache[tone] { return cached }
    let made: Data
    switch tone {
    case .ringback:
      // 440 + 480 Hz, 2 s on / 4 s off (looped).
      made = Self.wav(segments: [(2.0, [440, 480]), (4.0, [])])
    case .busy:
      // 480 + 620 Hz, 0.5 s on / 0.5 s off, four times.
      let beep: [(Double, [Double])] = [(0.5, [480, 620]), (0.5, [])]
      made = Self.wav(segments: Array(repeating: beep, count: 4).flatMap { $0 })
    case .ended:
      // Two short descending beeps.
      made = Self.wav(segments: [(0.16, [620]), (0.08, []), (0.2, [480]), (0.1, [])])
    }
    cache[tone] = made
    return made
  }

  /// Mono 16-bit PCM WAV of consecutive (seconds, frequencies) segments; an
  /// empty frequency list is silence. 8 ms fades avoid clicks.
  private static func wav(segments: [(Double, [Double])]) -> Data {
    var samples: [Int16] = []
    let fade = Int(Double(sampleRate) * 0.008)
    for (seconds, freqs) in segments {
      let count = Int(Double(sampleRate) * seconds)
      for i in 0..<count {
        guard !freqs.isEmpty else {
          samples.append(0)
          continue
        }
        let t = Double(i) / Double(sampleRate)
        var v = 0.0
        for f in freqs { v += sin(2 * .pi * f * t) }
        v /= Double(freqs.count)
        let edge = min(i, count - 1 - i)
        let gain = edge < fade ? Double(edge) / Double(fade) : 1
        samples.append(Int16(max(-1, min(1, v * 0.35 * gain)) * Double(Int16.max)))
      }
    }
    var data = Data()
    let byteCount = UInt32(samples.count * 2)
    func append<T>(_ value: T) {
      withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
    }
    data.append(contentsOf: Array("RIFF".utf8))
    append(UInt32(36 + byteCount).littleEndian)
    data.append(contentsOf: Array("WAVE".utf8))
    data.append(contentsOf: Array("fmt ".utf8))
    append(UInt32(16).littleEndian)
    append(UInt16(1).littleEndian)  // PCM
    append(UInt16(1).littleEndian)  // mono
    append(UInt32(sampleRate).littleEndian)
    append(UInt32(sampleRate * 2).littleEndian)  // byte rate
    append(UInt16(2).littleEndian)  // block align
    append(UInt16(16).littleEndian)  // bits per sample
    data.append(contentsOf: Array("data".utf8))
    append(byteCount.littleEndian)
    // iOS is little-endian, like WAV.
    samples.withUnsafeBytes { data.append(contentsOf: $0) }
    return data
  }
}
