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
///
/// Where it opens is told to the level interval, a few hundredths of a second:
/// a headset can open in the middle of a buffer, with the first syllable in it.
struct MicrophoneOpening {
  /// Between (b) and (c).
  private static let threshold: Float = 0.000_01
  /// A level still up after this long isn't (a): the link was already open,
  /// for a call or by another app.
  private static let leftoverDuration: TimeInterval = 0.3
  /// Other headsets may not follow the pattern. Past this, the user is told to
  /// speak whatever the level.
  private static let timeout: TimeInterval = 4

  /// How far into the recording the microphone hears from, in seconds, once
  /// it does.
  private(set) var openedAt: TimeInterval?
  var isOpen: Bool { openedAt != nil }
  private var wasDown = false
  /// How much has been heard so far, in seconds.
  private var heard: TimeInterval = 0

  /// Takes the levels (RMS, 0 to 1) of the next `duration` seconds of audio,
  /// one per `interval`; the last covers what's left.
  mutating func hear(_ levels: [Float], interval: TimeInterval, duration: TimeInterval) {
    for (index, level) in levels.enumerated() where openedAt == nil {
      let start = heard + Double(index) * interval
      let end = min(start + interval, heard + duration)
      let isUp = level >= Self.threshold
      if !isUp { wasDown = true }
      if isUp, wasDown {
        // From the start of the interval it came up in, so as to keep all of
        // what was said in it.
        openedAt = start
      } else if isUp, end > Self.leftoverDuration {
        openedAt = 0
      } else if end > Self.timeout {
        openedAt = end
      }
    }
    heard += duration
  }
}
