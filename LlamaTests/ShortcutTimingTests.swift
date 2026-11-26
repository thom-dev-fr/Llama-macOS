import XCTest

@testable import Llama

/// A tap and a hold are told apart by the key's own times (point 2 of the
/// review), however late the main thread handles them.
@MainActor
final class ShortcutTimingTests: XCTestCase {
  /// A microphone that takes 400 ms to open, blocking the main thread as it
  /// does: the release of a short press is handled once it's open.
  private func harness() -> Harness {
    let harness = Harness(model: Models.qwenASR)
    harness.recorder.startDelay = 0.4
    return harness
  }

  private func isRecording(_ harness: Harness, handsFree: Bool) -> Bool {
    if case .recording(_, let isHandsFree) = harness.controller.state {
      return isHandsFree == handsFree
    }
    return false
  }

  func testShortPressLeavesTheRecordingRunning() async {
    let harness = harness()
    let pressed = Harness.now
    harness.controller.shortcutPressed(at: pressed)
    XCTAssertGreaterThanOrEqual(Harness.now - pressed, 0.4, "The release is handled late")
    harness.controller.shortcutReleased(at: pressed + 0.1)
    XCTAssertTrue(isRecording(harness, handsFree: true))
    XCTAssertTrue(harness.controller.hud.model.isHandsFree)

    harness.recorder.receive(Audio.speech(seconds: 1), levels: [])
    harness.controller.shortcutPressed(at: Harness.now)
    guard case .transcribing = harness.controller.state else {
      return XCTFail("The second press ends the recording")
    }
    await waitUntil { harness.inserted == ["bonjour"] }
  }

  func testHoldEndsTheRecordingOnRelease() async {
    let harness = harness()
    let pressed = Harness.now
    harness.controller.shortcutPressed(at: pressed)
    harness.recorder.receive(Audio.speech(seconds: 1), levels: [])
    harness.controller.shortcutReleased(at: pressed + 0.35)
    let released = Date()
    guard case .transcribing = harness.controller.state else {
      return XCTFail("A 350 ms press is a hold")
    }
    XCTAssertEqual(harness.recorder.stops, 0, "Still recording the tail")
    await waitUntil { harness.recorder.stops == 1 }
    XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(released), 0.2)
    await waitUntil { harness.inserted == ["bonjour"] }
  }

  func testEscapeWhileRecording() async {
    for holds in [false, true] {
      let harness = harness()
      let pressed = Harness.now
      harness.controller.shortcutPressed(at: pressed)
      if !holds { harness.controller.shortcutReleased(at: pressed + 0.1) }
      harness.recorder.receive(Audio.speech(seconds: 1), levels: [])
      harness.controller.cancel()  // what Escape does
      XCTAssertTrue(harness.isIdle)
      XCTAssertEqual(harness.recorder.stops, 1)
      try? await Task.sleep(for: .milliseconds(300))
      XCTAssertFalse(harness.server.heardAnything)
      XCTAssertEqual(harness.inserted, [])
    }
  }
}
