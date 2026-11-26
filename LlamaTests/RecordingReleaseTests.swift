import XCTest

@testable import Llama

/// Recordings are let go of once they're no use (point 8 of the review). The
/// test keeps a hold of its own on the samples, and checks it's the only one.
@MainActor
final class RecordingReleaseTests: XCTestCase {
  private let portInUse = LlamaServerError.portInUse(port: 19931, by: "nc")

  func testRecorderKeepsNothingOnceStopped() {
    let recorder = AudioRecorder()
    recorder.reset(isBluetooth: false)
    recorder.receive(Audio.speech(seconds: DictationController.maxDuration), levels: [])
    var recording = recorder.stop()
    XCTAssertEqual(recording.samples.count, 1_920_000)
    XCTAssertEqual(recorder.recording.samples.count, 0)
    XCTAssertTrue(recording.isOnlyHolderOfItsSamples())
  }

  func testLetGoOfAfterSuccess() async {
    let harness = Harness(model: Models.qwenASR)
    harness.dictate(Audio.speech(seconds: 2))
    await waitUntil { harness.inserted == ["bonjour"] }
    XCTAssertEqual(harness.recorder.stopped?.isOnlyHolderOfItsSamples(), true)
  }

  func testLetGoOfOnEscape() {
    let harness = Harness(model: Models.qwenASR)
    harness.tap()
    harness.recorder.receive(Audio.speech(seconds: 2), levels: [])
    harness.controller.cancel()
    XCTAssertEqual(harness.recorder.stopped?.isOnlyHolderOfItsSamples(), true)
  }

  func testKeptUntilDismissedAfterAFailure() async {
    let harness = Harness(model: Models.qwenASR)
    harness.server.status = .down(portInUse)
    harness.dictate(Audio.speech(seconds: 2))
    await waitUntil { harness.isFailed }
    // Only the action: the card holds the recording too.
    let dismiss = action("Dismiss", in: harness)
    XCTAssertNotNil(action("Retry", in: harness))
    dismiss?()
    XCTAssertTrue(harness.isIdle)
    XCTAssertEqual(harness.recorder.stopped?.isOnlyHolderOfItsSamples(), true, "Card and state let go")
  }

  private func action(_ title: String, in harness: Harness) -> (() -> Void)? {
    guard case .message(let card) = harness.controller.hud.model.phase else { return nil }
    return card.actions.first { $0.title == title }?.perform
  }

  func testKeptThroughARetryUntilItEnds() async {
    let harness = Harness(model: Models.qwenASR)
    harness.server.status = .down(portInUse)
    let samples = Audio.speech(seconds: 2)
    harness.dictate(samples)
    await waitUntil { harness.isFailed }

    harness.server.status = .starting
    harness.controller.retry()
    try? await Task.sleep(for: .milliseconds(300))
    // Still waiting for the server: the attempt holds the recording.
    var copy = harness.recorder.stopped!
    XCTAssertFalse(copy.isOnlyHolderOfItsSamples())

    harness.server.status = .up
    await waitUntil { harness.inserted == ["bonjour"] }
    let wav = harness.server.requests.last?.httpBody?.count ?? 0
    XCTAssertGreaterThan(wav, samples.count * 2, "All of it was sent")
    XCTAssertEqual(harness.recorder.stopped?.isOnlyHolderOfItsSamples(), true)
  }

  func testLetGoOfBeforeTheRewrite() async {
    let harness = Harness(model: Models.gemma12B)
    TestDefaults.use([
      "dictationLanguage": "en", "dictationVocabulary": [String](), "dictationRewrites": true,
    ])
    defer { TestDefaults.reset() }
    harness.server.answer = { _ in
      ["choices": [["message": ["content": "bonjour"], "finish_reason": "stop"]]]
    }
    var heldDuringRewrite: Bool?
    harness.server.beforeAnswering = { [unowned harness] _ in
      guard harness.server.requests.count == 2 else { return }  // the Rewrite
      heldDuringRewrite = harness.recorder.stopped?.isOnlyHolderOfItsSamples() == false
    }
    harness.dictate(Audio.speech(seconds: 2))
    await waitUntil { harness.inserted == ["bonjour"] }
    XCTAssertEqual(harness.server.requests.count, 2, "Transcribed, then rewritten")
    XCTAssertEqual(heldDuringRewrite, false)
  }
}
