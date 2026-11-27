import Testing

@testable import Llama

extension AppTests {
  /// Recordings are let go of once they're no use. The test keeps a hold of
  /// its own on the samples, and checks it's the only one.
  @MainActor
  struct RecordingReleaseTests {
    private let portInUse = LlamaServerError.portInUse(port: 19931, by: "nc")

    /// Whether the samples the recorder last handed over are held by nothing
    /// but the test.
    private func isReleased(_ harness: Harness) -> Bool? {
      harness.recorder.stopped?.isOnlyHolderOfItsSamples()
    }

    @Test func `Recorder keeps nothing once stopped`() {
      let recorder = AudioRecorder()
      recorder.reset(isBluetooth: false)
      recorder.receive(Audio.speech(seconds: DictationController.maxDuration), levels: [])
      var recording = recorder.stop()
      #expect(recording.samples.count == 1_920_000)
      #expect(recorder.recording.samples.count == 0)
      let isOnlyHolder = recording.isOnlyHolderOfItsSamples()
      #expect(isOnlyHolder)
    }

    @Test func `Let go of after success`() async {
      let harness = Harness(model: Models.qwenASR)
      harness.dictate(Audio.speech(seconds: 2))
      await waitUntil { harness.inserted == ["bonjour"] }
      #expect(isReleased(harness) == true)
    }

    @Test func `Let go of on escape`() {
      let harness = Harness(model: Models.qwenASR)
      harness.tap()
      harness.recorder.receive(Audio.speech(seconds: 2), levels: [])
      harness.controller.cancel()
      #expect(isReleased(harness) == true)
    }

    @Test func `Kept until dismissed after a failure`() async throws {
      let harness = Harness(model: Models.qwenASR)
      harness.server.status = .down(portInUse)
      harness.dictate(Audio.speech(seconds: 2))
      await waitUntil { harness.isFailed }
      // Only the action: the card holds the recording too.
      let dismiss = try #require(action("Dismiss", in: harness))
      #expect(action("Retry", in: harness) != nil)
      dismiss()
      #expect(harness.isIdle)
      #expect(isReleased(harness) == true, "Card and state let go")
    }

    private func action(_ title: String, in harness: Harness) -> (() -> Void)? {
      guard case .message(let card) = harness.controller.hud.model.phase else { return nil }
      return card.actions.first { $0.title == title }?.perform
    }

    @Test func `Kept through a retry until it ends`() async throws {
      let harness = Harness(model: Models.qwenASR)
      harness.server.status = .down(portInUse)
      let samples = Audio.speech(seconds: 2)
      harness.dictate(samples)
      await waitUntil { harness.isFailed }

      harness.server.status = .starting
      harness.controller.retry()
      try? await Task.sleep(for: .milliseconds(300))
      // Still waiting for the server: the attempt holds the recording.
      var copy = try #require(harness.recorder.stopped)
      let isOnlyHolder = copy.isOnlyHolderOfItsSamples()
      #expect(!isOnlyHolder)

      harness.server.status = .up
      await waitUntil { harness.inserted == ["bonjour"] }
      let wav = harness.server.requests.last?.httpBody?.count ?? 0
      #expect(wav > samples.count * 2, "All of it was sent")
      #expect(isReleased(harness) == true)
    }

    @Test func `Let go of before the rewrite`() async {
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
      #expect(harness.server.requests.count == 2, "Transcribed, then rewritten")
      #expect(heldDuringRewrite == false)
    }
  }
}
