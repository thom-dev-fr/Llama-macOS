import Foundation

/// Tells when a Bluetooth microphone starts hearing, from the level of what it
/// delivers.
///
/// macOS opens a headset's microphone link when recording starts -- every time,
/// since it closes it once recording stops -- and hands out audio from the
/// first moment, before there's any. With AirPods Pro that audio is (a) the
/// fading end of the previous recording, for 100 ms, then (b) next to nothing,
/// under a millionth of full scale, for about a second and a half, then (c) the
/// microphone, never under a ten-thousandth even in a silent room. So the link
/// is open when the level comes back up after having been down.
struct MicrophoneOpening {
  /// Between (b) and (c).
  private static let threshold: Float = 0.000_01
  /// A level still up after this long isn't (a): the link was already open,
  /// for a call or by another app.
  private static let leftoverDuration: TimeInterval = 0.3
  /// Other headsets may not follow the pattern. Past this, the user is told to
  /// speak whatever the level.
  private static let timeout: TimeInterval = 4

  private(set) var isOpen = false
  private var wasDown = false
  private var elapsed: TimeInterval = 0

  /// Takes the next `levels` (RMS, 0 to 1), each over `interval` seconds.
  mutating func hear(_ levels: [Float], interval: TimeInterval) {
    for level in levels where !isOpen {
      elapsed += interval
      let isUp = level >= Self.threshold
      if !isUp { wasDown = true }
      isOpen =
        isUp && (wasDown || elapsed > Self.leftoverDuration) || elapsed > Self.timeout
    }
  }
}
