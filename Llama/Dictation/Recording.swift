import Foundation

/// Recorded speech: 16 kHz mono PCM16, the rate speech models take. Lives in
/// memory only -- a recording is never written to disk.
struct Recording {
  static let sampleRate = 16_000

  var samples: [Int16] = []
  /// The sample the microphone opened at. Nothing before it was heard: it's
  /// what a Bluetooth headset hands out while it opens, the end of the last
  /// recording among it (see `MicrophoneOpening`).
  var openedAt = 0

  var duration: TimeInterval { Double(samples.count) / Double(Self.sampleRate) }

  var openDuration: TimeInterval {
    Double(samples.count - openedAt) / Double(Self.sampleRate)
  }

  var afterOpening: Recording { Recording(samples: Array(samples[openedAt...])) }

  func meterLevels(count: Int) -> [Float] {
    let open = samples[openedAt...]
    guard count > 0, open.count >= count else { return [] }
    return (0..<count).map { index in
      let start = open.startIndex + open.count * index / count
      let end = open.startIndex + open.count * (index + 1) / count
      return Self.meterLevel(open[start..<end])
    }
  }

  /// The level of `samples` as a meter shows it, from 0 to 1: -50 dB to -15 dB,
  /// the range speech moves in.
  static func meterLevel(_ samples: ArraySlice<Int16>) -> Float {
    let decibels = 20 * log10(max(rms(samples), 0.000_01))
    return min(max((decibels + 50) / 35, 0), 1)
  }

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
  /// speech, so a "floor" that is itself speech -- counts as silent.
  ///
  /// Only what's after `openedAt` is looked at, and kept: before, the silence
  /// would make the floor zero and any noise speech, and the end of the last
  /// recording would be taken for speech.
  ///
  /// With `leniently`, the lower bound is all there is, for when the user says
  /// they did speak.
  func trimmedToSpeech(leniently: Bool = false) -> Recording? {
    let levels = Self.frameLevels(samples[openedAt...])
    guard !levels.isEmpty else { return nil }
    let threshold = Self.speechThreshold(levels, leniently: leniently)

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
    let start = openedAt + max(first - margin, 0) * Self.frame
    let end = min(openedAt + (last + 1 + margin) * Self.frame, samples.count)
    return Recording(samples: Array(samples[start..<end]))
  }

  /// Where a piece of the recording from `openedAt` should end, to be no
  /// longer than `upper` samples and no shorter than `lower`: in the middle of
  /// the longest pause between the two -- most likely the end of a sentence --
  /// or at `upper` when the user didn't pause. An index into `samples`.
  ///
  /// Pieces cut so of 5 min of speech came out as whole as all of it at once
  /// (Qwen3-ASR, Gemma 4 E2B): within a point of it, and in half the time. With
  /// LFM3, which stops writing after a minute, 99% of the words instead of 9%.
  func pieceEnd(from lower: Int, to upper: Int) -> Int {
    let open = samples[openedAt..<min(openedAt + upper, samples.count)]
    let levels = Self.frameLevels(open)
    guard !levels.isEmpty else { return openedAt + upper }
    let threshold = Self.speechThreshold(levels, leniently: false)

    // A pause is what speech isn't, for at least 300 ms -- a breath between
    // sentences is about that.
    var best: (middle: Int, length: Int)?
    var run = 0
    // One past the end, so that a pause the piece ends in counts too.
    for index in 0...levels.count {
      if index < levels.count, levels[index] < threshold {
        run += 1
        continue
      }
      let middle = (index - run / 2) * Self.frame
      if run >= 15, middle >= lower, run >= best?.length ?? 0 {
        best = (middle, run)
      }
      run = 0
    }
    return openedAt + (best?.middle ?? upper)
  }

  /// Whether the recording ends in a pause of at least 300 ms, by the noise
  /// floor of its last 30 s: where a piece of it can end as it's made.
  var endsInPause: Bool {
    let recent = samples[max(openedAt, samples.count - 30 * Self.sampleRate)...]
    let levels = Self.frameLevels(recent)
    guard levels.count >= 15 else { return false }
    let threshold = Self.speechThreshold(levels, leniently: false)
    return levels.suffix(15).allSatisfy { $0 < threshold }
  }

  /// The recording in two, cut at its longest pause in the middle half.
  var halves: (Recording, Recording) {
    let open = afterOpening
    let end = open.pieceEnd(from: open.samples.count / 4, to: open.samples.count * 3 / 4)
    return (
      Recording(samples: Array(open.samples[..<end])),
      Recording(samples: Array(open.samples[end...]))
    )
  }

  private static let frame = sampleRate / 50  // 20 ms

  private static func frameLevels(_ samples: ArraySlice<Int16>) -> [Float] {
    stride(from: samples.startIndex, to: samples.endIndex - frame + 1, by: frame).map {
      rms(samples[$0..<($0 + frame)])
    }
  }

  /// The level speech is above, from the recording's noise floor: see
  /// `trimmedToSpeech`.
  private static func speechThreshold(_ levels: [Float], leniently: Bool) -> Float {
    let room = levels.sorted()
    let floor = room[room.count / 10]
    return leniently ? 0.003 : min(max(floor * 3, 0.003), 0.02)
  }

  /// Gemma returns nothing for a word cut close.
  func padded(to duration: TimeInterval) -> Recording {
    let missing = Int(duration * Double(Self.sampleRate)) - samples.count
    guard missing > 0 else { return self }
    let silence = [Int16](repeating: 0, count: missing / 2)
    return Recording(samples: silence + samples + silence)
  }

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
