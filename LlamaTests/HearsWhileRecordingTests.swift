import XCTest

@testable import Llama

/// Models that hear the recording as it's made, through `/v1/realtime`, and
/// write it out once it's complete.
@MainActor
final class HearsWhileRecordingTests: XCTestCase {
  func testLFM3HearsTheRecordingInTheLanguagePicked() async {
    let harness = Harness(model: Models.lfm3Audio)
    TestDefaults.use(["dictationLanguage": "fr", "dictationVocabulary": ["Qwen3"]])
    harness.dictate(Audio.speech(seconds: 4))  // long enough to be streamed
    await waitUntil { harness.inserted == ["bonjour"] }
    XCTAssertEqual(harness.server.requests.count, 0, "Nothing sent over HTTP")
    XCTAssertEqual(harness.server.sockets.count, 1)
    let socket = harness.server.sockets[0]
    XCTAssertFalse(
      socket.url.absoluteString.contains("intent"),
      "With the intent, LFM3-Audio would transcribe live, in no language in particular")
    let session = socket.sent[0]["session"] as! [String: Any]
    XCTAssertEqual(session["type"] as? String, "transcription")
    let input = (session["audio"] as! [String: Any])["input"] as! [String: Any]
    let transcription = input["transcription"] as! [String: Any]
    XCTAssertEqual(transcription["language"] as? String, "fr")
    XCTAssertNil(transcription["prompt"], "LFM3 writes a vocabulary out")
    XCTAssertFalse(socket.audio.isEmpty)
  }

  func testLFM3SendsShortSpeechOverHTTP() async {
    let harness = Harness(model: Models.lfm3Audio)
    harness.dictate(Audio.speech(seconds: 2))
    await waitUntil { harness.inserted == ["bonjour"] }
    XCTAssertEqual(harness.server.requests.map(\.url?.path), ["/v1/audio/transcriptions"])
  }

  func testLFM3FallsBackToHTTPWhenOnlyTheSocketFails() async {
    let harness = Harness(model: Models.lfm3Audio)
    harness.server.makeSocket = {
      let socket = FakeSocket(url: $0)
      socket.failsAtOnce = true
      return socket
    }
    harness.dictate(Audio.speech(seconds: 4))
    await waitUntil { harness.inserted == ["bonjour"] }
    XCTAssertEqual(harness.server.sockets.count, 1)
    XCTAssertEqual(harness.server.requests.map(\.url?.path), ["/v1/audio/transcriptions"])
  }

  func testOnlyALiveModelAsksForLiveTranscription() async {
    let live = Harness(model: Models.voxtral)
    live.dictate(Audio.speech(seconds: 4))
    await waitUntil { live.inserted == ["bonjour"] }
    XCTAssertTrue(live.server.sockets[0].url.absoluteString.contains("intent=transcription"))

    let prompted = Harness(model: Models.gemmaE2B)
    prompted.dictate(Audio.speech(seconds: 4))
    await waitUntil { prompted.inserted == ["bonjour"] }
    XCTAssertFalse(prompted.server.sockets[0].url.absoluteString.contains("intent"))
  }

  func testBatchModelsThatCantStreamDont() {
    XCTAssertFalse(DictationModel.hearsWhileRecording(Models.qwenASR))
    XCTAssertFalse(DictationModel.hearsWhileRecording(Models.gemma12B))
    XCTAssertFalse(DictationModel.hearsWhileRecording(Models.voxtral), "It writes as it hears")
  }
}
