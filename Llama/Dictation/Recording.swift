import Foundation

/// Recorded speech: 16 kHz mono PCM16, the rate speech models take. Lives in
/// memory only -- a recording is never written to disk.
struct Recording {
  static let sampleRate = 16_000

  var samples: [Int16] = []
  /// The sample the microphone had opened by. Nothing before it is the room
  /// the user speaks in (see `MicrophoneOpening`).
  var openedAt = 0

  var duration: TimeInterval { Double(samples.count) / Double(Self.sampleRate) }

  /// The recording cut down to its speech, or nil when there is none.
  ///
  /// Models can't be trusted with silence: given three seconds of it, LFM3
  /// transcribes a plausible sentence out of nothing. So whether anyone spoke
  /// is decided here, from the level alone, before a model sees the audio.
  ///
  /// The threshold follows the recording's own noise floor (its quietest tenth
  /// of frames), so a fan or a hissy microphone isn't taken for speech, between
  /// bounds that keep it sensible: never so low that a digitally silent input
  /// counts as noise, never so high that a recording with no pause in it -- all
  /// speech, so a "floor" that is itself speech -- counts as silent. The floor
  /// is taken once the microphone is open: the silence before that would make
  /// it zero, and any noise speech.
  ///
  /// With `leniently`, the lower bound is all there is, for when the user says
  /// they did speak.
  func trimmedToSpeech(leniently: Bool = false) -> Recording? {
    let frame = Self.sampleRate / 50  // 20 ms
    let levels = stride(from: 0, to: samples.count - frame + 1, by: frame).map {
      Self.rms(samples[$0..<($0 + frame)])
    }
    guard !levels.isEmpty else { return nil }

    let open = levels.dropFirst(openedAt / frame)
    let room = (open.isEmpty ? levels[...] : open).sorted()
    let floor = room[room.count / 10]
    let threshold = leniently ? 0.003 : min(max(floor * 3, 0.003), 0.02)

    // Speech holds its level for a while; a key click or a bump on the desk is
    // a frame or two. Only runs of at least 80 ms count.
    var first: Int?
    var last = 0
    var run = 0
    for (index, level) in levels.enumerated() {
      run = level >= threshold ? run + 1 : 0
      if run >= 4 {
        first = first ?? index - run + 1
        last = index
      }
    }
    guard let first else { return nil }

    // Room on both sides for soft consonants, which fall under the threshold.
    let margin = 15  // 300 ms
    let start = max(first - margin, 0) * frame
    let end = min((last + 1 + margin) * frame, samples.count)
    return Recording(samples: Array(samples[start..<end]))
  }

  /// The recording with silence around it, up to `duration`. Gemma returns
  /// nothing for a word cut close.
  func padded(to duration: TimeInterval) -> Recording {
    let missing = Int(duration * Double(Self.sampleRate)) - samples.count
    guard missing > 0 else { return self }
    let silence = [Int16](repeating: 0, count: missing / 2)
    return Recording(samples: silence + samples + silence)
  }

  /// RMS level of `samples`, from 0 to 1.
  static func rms(_ samples: ArraySlice<Int16>) -> Float {
    guard !samples.isEmpty else { return 0 }
    let sum = samples.reduce(Float(0)) { sum, sample in
      let value = Float(sample) / 32_768
      return sum + value * value
    }
    return (sum / Float(samples.count)).squareRoot()
  }

  /// The samples as raw little-endian bytes.
  static func bytes(_ samples: [Int16]) -> Data {
    samples.withUnsafeBufferPointer { Data(buffer: $0) }
  }

  /// The recording as a WAV file.
  var wav: Data {
    let pcm = Self.bytes(samples)
    var data = Data()
    func append<T: FixedWidthInteger>(_ value: T) {
      withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    data.append(Data("RIFF".utf8))
    append(UInt32(36 + pcm.count))
    data.append(Data("WAVEfmt ".utf8))
    append(UInt32(16))  // header size
    append(UInt16(1))  // PCM
    append(UInt16(1))  // mono
    append(UInt32(Self.sampleRate))
    append(UInt32(Self.sampleRate * 2))  // bytes per second
    append(UInt16(2))  // bytes per frame
    append(UInt16(16))  // bits per sample
    data.append(Data("data".utf8))
    append(UInt32(pcm.count))
    data.append(pcm)
    return data
  }
}
