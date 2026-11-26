import XCTest

@testable import Llama

/// What a Bluetooth microphone hands out before it opens never counts as
/// speech, nor reaches a model; what's said as it opens does (point 3 of the
/// review).
@MainActor
final class MicrophoneOpeningTests: XCTestCase {
  private static let residue = [Int16](repeating: 6_000, count: 1_600)  // 100 ms
  /// Under PCM16's smallest step, as the link is before it opens.
  private static let closed: Float = 0.000_000_1
  /// A silent room, once it's open.
  private static let room: Float = 0.000_1

  /// 100 ms of the last recording's end, then 2 s of nothing, the microphone
  /// opening after the first second.
  private var residueThenSilence: Recording {
    var recording = Recording(samples: Self.residue + Audio.silence(seconds: 2))
    recording.openedAt = 16_000
    return recording
  }

  func testResidueBeforeTheOpeningIsNotSpeech() {
    XCTAssertNil(residueThenSilence.trimmedToSpeech())
    XCTAssertNil(residueThenSilence.trimmedToSpeech(leniently: true))
  }

  /// A headset opening: the end of the last recording, a link that's down,
  /// then the room.
  private func open(_ recorder: AudioRecorder, then samples: [Int16] = Audio.silence(seconds: 1)) {
    recorder.reset(isBluetooth: true)
    recorder.receive(Self.residue, levels: [0.2, 0.2, 0.2, 0.2])
    recorder.receive(Audio.silence(seconds: 0.9), level: Self.closed)
    XCTAssertFalse(recorder.isLive)
    recorder.receive(samples, level: Self.room)
  }

  func testRecorderHandsOverNothingFromBeforeTheOpening() {
    let recorder = AudioRecorder()
    var handedOver: [Int16] = []
    recorder.onChunk = { handedOver += $0 }
    open(recorder)
    XCTAssertTrue(recorder.isLive)
    XCTAssertEqual(recorder.recording.openedAt, 16_000)
    XCTAssertEqual(handedOver.count, 16_000)
    XCTAssertFalse(handedOver.contains(6_000))
    XCTAssertNil(recorder.stop().trimmedToSpeech(leniently: true))
  }

  func testSpeechInTheBufferItOpensInIsKept() {
    let recorder = AudioRecorder()
    var handedOver: [Int16] = []
    recorder.onChunk = { handedOver += $0 }
    recorder.reset(isBluetooth: true)
    recorder.receive(Self.residue, levels: [0.2, 0.2, 0.2, 0.2])
    recorder.receive(Audio.silence(seconds: 0.9), level: Self.closed)
    // Opens halfway through a buffer, on the first syllable.
    let speech = Audio.speech(seconds: 0.6, amplitude: 5_000)
    recorder.receive(
      Audio.silence(seconds: 0.05) + speech[..<800],
      levels: [Self.closed, Self.closed, 0.1, 0.1])
    recorder.receive(Array(speech[800...]), level: 0.1)

    XCTAssertEqual(recorder.recording.openedAt, 16_800)
    XCTAssertEqual(handedOver, speech, "All of the speech, and only it")
    let trimmed = recorder.stop().trimmedToSpeech()
    XCTAssertEqual(trimmed?.samples, speech)
  }

  func testWiredMicrophoneHearsFromTheFirstBuffer() {
    let recorder = AudioRecorder()
    var handedOver: [Int16] = []
    recorder.onChunk = { handedOver += $0 }
    recorder.reset(isBluetooth: false)
    let speech = Audio.speech(seconds: 0.5, amplitude: 5_000)
    recorder.receive(speech, levels: [])
    XCTAssertTrue(recorder.isLive)
    XCTAssertEqual(recorder.recording.openedAt, 0)
    XCTAssertEqual(handedOver, speech)
    XCTAssertEqual(recorder.stop().trimmedToSpeech()?.samples, speech)
  }

  func testOpenAllAlongKeepsTheStart() {
    // A link a call left open: up from the start, never down.
    let recorder = AudioRecorder()
    var handedOver: [Int16] = []
    recorder.onChunk = { handedOver += $0 }
    recorder.reset(isBluetooth: true)
    let speech = Audio.speech(seconds: 0.5, amplitude: 5_000)
    recorder.receive(speech, level: 0.1)
    XCTAssertEqual(recorder.recording.openedAt, 0)
    XCTAssertEqual(handedOver, speech)
  }

  // MARK: - Through to the model

  private func dictateThroughAHeadset(
    _ model: Model, then samples: [Int16]
  ) -> Harness {
    let harness = Harness(model: model)
    harness.recorder.isBluetooth = true
    harness.tap()
    harness.recorder.receive(Self.residue, levels: [0.2, 0.2, 0.2, 0.2])
    harness.recorder.receive(Audio.silence(seconds: 0.9), level: Self.closed)
    harness.recorder.receive(samples, level: Self.room)
    harness.controller.shortcutPressed(at: Harness.now)
    return harness
  }

  func testStreamsCarryNoResidue() async {
    for model in [Models.voxtral, Models.gemmaE2B] {
      let harness = dictateThroughAHeadset(model, then: Audio.silence(seconds: 3.5))
      await waitUntil { harness.message == "Nothing heard" }
      XCTAssertEqual(harness.server.sockets.count, 1, model.id)
      let audio = harness.server.sockets[0].audio
      XCTAssertFalse(audio.isEmpty, model.id)
      XCTAssertFalse(audio.contains(6_000), "\(model.id) heard the last recording")
      XCTAssertEqual(harness.server.requests, [], model.id)
      XCTAssertEqual(harness.inserted, [])
    }
  }

  func testSpeechAfterTheOpeningReachesTheModel() async {
    let speech = Audio.speech(seconds: 1, amplitude: 5_000)
    let harness = dictateThroughAHeadset(Models.qwenASR, then: Audio.silence(seconds: 0.5) + speech)
    await waitUntil { harness.inserted == ["bonjour"] }
    let wav = harness.server.requests.first.flatMap(\.httpBody).map(Self.samples(inWAVIn:)) ?? []
    XCTAssertFalse(wav.contains(6_000))
    XCTAssertTrue(wav.starts(with: Audio.silence(seconds: 0.2)), "The margin, from the room")
    XCTAssertTrue(
      wav.dropFirst(Int(0.3 * 16_000)).starts(with: speech.prefix(16_000 - 400)),
      "The speech, from its start")
  }

  /// The samples of the WAV file in a multipart body.
  private static func samples(inWAVIn body: Data) -> [Int16] {
    // `Recording.wav`: 36 bytes from "RIFF" to "data", then the size.
    guard let riff = body.range(of: Data("RIFF".utf8)) else { return [] }
    let header = riff.lowerBound + 40
    let size = body[header..<header + 4].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    let pcm = body[(header + 4)..<(header + 4 + Int(size))]
    return pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
  }
}
