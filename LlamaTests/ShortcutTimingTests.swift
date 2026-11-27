import Foundation
import Testing

@testable import Llama

extension AppTests {
  /// A tap and a hold are told apart by the key's own times, however late the
  /// main thread handles them.
  @MainActor
  struct ShortcutTimingTests {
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

    @Test func `Short press leaves the recording running`() async {
      let harness = harness()
      let pressed = Harness.now
      harness.controller.shortcutPressed(at: pressed)
      #expect(Harness.now - pressed >= 0.4, "The release is handled late")
      harness.controller.shortcutReleased(at: pressed + 0.1)
      #expect(isRecording(harness, handsFree: true))
      #expect(harness.controller.hud.model.isHandsFree)

      harness.recorder.receive(Audio.speech(seconds: 1), levels: [])
      harness.controller.shortcutPressed(at: Harness.now)
      guard case .transcribing = harness.controller.state else {
        Issue.record("The second press ends the recording")
        return
      }
      await waitUntil { harness.inserted == ["bonjour"] }
    }

    @Test func `Hold ends the recording on release`() async {
      let harness = harness()
      let pressed = Harness.now
      harness.controller.shortcutPressed(at: pressed)
      harness.recorder.receive(Audio.speech(seconds: 1), levels: [])
      harness.controller.shortcutReleased(at: pressed + 0.35)
      let released = Date()
      guard case .transcribing = harness.controller.state else {
        Issue.record("A 350 ms press is a hold")
        return
      }
      #expect(harness.recorder.stops == 0, "Still recording the tail")
      await waitUntil { harness.recorder.stops == 1 }
      #expect(Date().timeIntervalSince(released) >= 0.2)
      await waitUntil { harness.inserted == ["bonjour"] }
    }

    @Test(arguments: [false, true])
    func `Escape while recording`(holds: Bool) async {
      let harness = harness()
      let pressed = Harness.now
      harness.controller.shortcutPressed(at: pressed)
      if !holds { harness.controller.shortcutReleased(at: pressed + 0.1) }
      harness.recorder.receive(Audio.speech(seconds: 1), levels: [])
      harness.controller.cancel()  // what Escape does
      #expect(harness.isIdle)
      #expect(harness.recorder.stops == 1)
      try? await Task.sleep(for: .milliseconds(300))
      #expect(!harness.server.heardAnything)
      #expect(harness.inserted == [])
    }
  }
}
