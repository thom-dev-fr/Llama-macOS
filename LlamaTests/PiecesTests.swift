import Foundation
import Testing

@testable import Llama

extension AppTests {
  /// A dictation too long for the model in one request goes in pieces, cut
  /// where the user pauses and transcribed while they go on speaking.
  @MainActor
  struct PiecesTests {
    /// Speech with a pause of `pause` seconds every `every` seconds.
    private func speech(seconds: Double, every: Double = 10, pause: Double = 0.5) -> [Int16] {
      var samples: [Int16] = []
      while Double(samples.count) / Double(Recording.sampleRate) < seconds {
        samples += Audio.speech(seconds: every) + Audio.silence(seconds: pause)
      }
      return samples
    }

    private func seconds(_ value: Double) -> Int { Int(value * Double(Recording.sampleRate)) }

    private static let tooLong: [String: Any] = [
      "error": [
        "message": "request (4344 tokens) exceeds the available context size (4096 tokens)",
        "type": "exceed_context_size_error",
      ]
    ]

    // MARK: Where pieces end

    @Test func `A piece ends in the middle of its longest pause`() {
      let samples =
        Audio.speech(seconds: 10) + Audio.silence(seconds: 0.4) + Audio.speech(seconds: 10)
        + Audio.silence(seconds: 0.8) + Audio.speech(seconds: 10)
      let end = Recording(samples: samples).pieceEnd(from: seconds(5), to: seconds(30))
      #expect(abs(end - seconds(20.8)) <= seconds(0.04))
    }

    @Test func `Without a pause, a piece ends at its longest`() {
      let recording = Recording(samples: Audio.speech(seconds: 30))
      #expect(recording.pieceEnd(from: seconds(10), to: seconds(20)) == seconds(20))
    }

    @Test func `A pause before the lower bound doesn't count`() {
      let samples = Audio.speech(seconds: 3) + Audio.silence(seconds: 1) + Audio.speech(seconds: 30)
      let end = Recording(samples: samples).pieceEnd(from: seconds(10), to: seconds(20))
      #expect(end == seconds(20))
    }

    @Test func `Halves are cut at the pause in the middle`() {
      let samples =
        Audio.speech(seconds: 20) + Audio.silence(seconds: 0.5) + Audio.speech(seconds: 20)
      let (first, second) = Recording(samples: samples).halves
      #expect(abs(first.duration - 20.25) < 0.05)
      #expect(first.samples.count + second.samples.count == samples.count)
    }

    @Test func `Pieces are short of the longest request`() {
      for model in [Models.voxtral, Models.qwenASR, Models.lfm3Audio, Models.cohere] {
        #expect(DictationModel.pieceLength(for: model) < DictationModel.longestRequest(for: model))
      }
    }

    // MARK: Dictating

    @Test func `A long dictation goes in pieces while it's recorded`() async throws {
      let harness = Harness(model: Models.qwenASR)
      let length = DictationModel.pieceLength(for: Models.qwenASR)
      harness.tap()
      harness.recorder.receive(speech(seconds: 3 * length), levels: [])
      // Before the user is done.
      await waitUntil { harness.controller.hud.model.liveText == "bonjour bonjour bonjour" }
      #expect(harness.server.requests.count == 3)
      #expect(harness.recorder.recording.openDuration < length)
      harness.controller.shortcutPressed(at: Harness.now)
      await waitUntil { harness.inserted == ["bonjour bonjour bonjour bonjour"] }
      #expect(harness.server.requests.count == 4)
    }

    @Test func `A model that writes once it's done goes over HTTP once in pieces`() async {
      let harness = Harness(model: Models.lfm3Audio)
      harness.tap()
      await waitUntil { harness.server.sockets.count == 1 }
      record(speech(seconds: 100), into: harness)
      await waitUntil { harness.server.requests.count == 2 }
      harness.controller.shortcutPressed(at: Harness.now)
      await waitUntil { harness.inserted == ["bonjour bonjour bonjour"] }
      #expect(harness.server.sockets.count == 1)
      let committed = harness.server.sockets[0].sent.contains {
        $0["type"] as? String == "input_audio_buffer.commit"
      }
      #expect(!committed, "Its session was let go of")
    }

    /// Feeds `samples` a second at a time, as a microphone would, with the
    /// controller's tick after each.
    private func record(_ samples: [Int16], into harness: Harness) {
      for start in stride(from: 0, to: samples.count, by: Recording.sampleRate) {
        let end = min(start + Recording.sampleRate, samples.count)
        harness.recorder.receive(Array(samples[start..<end]), levels: [])
        harness.controller.tick()
      }
    }

    @Test func `A Live Model's session hands over to the next at a pause`() async {
      let model = Models.voxtral
      let harness = Harness(model: model)
      harness.tap()
      let length = DictationModel.pieceLength(for: model)
      record(speech(seconds: 2.2 * length), into: harness)
      harness.controller.shortcutPressed(at: Harness.now)
      // Voxtral's pieces are minutes long, slow to look through in a debug build.
      await waitUntil(timeout: 30) { !harness.inserted.isEmpty || harness.isFailed }
      let sockets = harness.server.sockets
      // Cut at the first pause past half the length: one every 21 s here.
      // The last may have heard nothing: the speech ended in a pause.
      let heardAny = sockets.filter { !$0.audio.isEmpty }
      #expect(heardAny.count >= 3)
      #expect(harness.inserted == [heardAny.map { _ in "bonjour" }.joined(separator: " ")])
      #expect(harness.server.requests.isEmpty, "Nothing sent over HTTP")
      let heard = heardAny.map { Double($0.audio.count) / Double(Recording.sampleRate) }
      #expect(heard.allSatisfy { $0 <= length + 1 }, "\(heard)")
      #expect(heard.dropLast().allSatisfy { $0 >= length / 2 }, "The last is what was left")
      let total = heard.reduce(0, +)
      #expect(abs(total - Double(speech(seconds: 2.2 * length).count) / 16_000) < 1)
    }

    @Test func `The next session waits for the one before`() async {
      let harness = Harness(model: Models.voxtral)
      // The first never writes: its audio stays with it.
      harness.server.makeSocket = { url in
        let socket = FakeSocket(url: url)
        if harness.server.sockets.isEmpty { socket.answersCommit = false }
        return socket
      }
      harness.tap()
      let length = DictationModel.pieceLength(for: Models.voxtral)
      record(speech(seconds: 1.2 * length), into: harness)
      try? await Task.sleep(for: .milliseconds(200))
      #expect(harness.server.sockets.count == 1, "The second isn't connected yet")
      harness.controller.cancel()
    }

    @Test func `What the model can't take whole goes in two`() async {
      let harness = Harness(model: Models.qwenASR)
      // A minute is too much: a server given less context than expected.
      harness.server.statusCode = { ($0.httpBody?.count ?? 0) > 1_500_000 ? 400 : 200 }
      harness.server.answer = {
        ($0.httpBody?.count ?? 0) > 1_500_000 ? Self.tooLong : ["text": "bonjour"]
      }
      harness.dictate(speech(seconds: 60, every: 30))
      await waitUntil { harness.inserted == ["bonjour bonjour"] }
      #expect(harness.server.requests.count == 3)
    }

    @Test func `A piece that fails keeps what was transcribed`() async throws {
      let harness = Harness(model: Models.qwenASR)
      let length = DictationModel.pieceLength(for: Models.qwenASR)
      var failing = true
      harness.server.statusCode = { _ in harness.server.requests.count == 2 && failing ? 500 : 200 }
      harness.tap()
      harness.recorder.receive(speech(seconds: 2.5 * length), levels: [])
      await waitUntil { harness.server.requests.count == 2 }
      harness.controller.shortcutPressed(at: Harness.now)
      await waitUntil { harness.isFailed }
      #expect(harness.controller.lastText == "bonjour", "In the menu meanwhile")
      #expect(harness.server.requests.count == 2, "Nothing more sent once one failed")
      #expect(harness.inserted.isEmpty)

      failing = false
      harness.controller.retry()
      await waitUntil { !harness.inserted.isEmpty }
      let sent = harness.server.requests.count - 1  // the one that failed
      #expect(harness.inserted == [Array(repeating: "bonjour", count: sent).joined(separator: " ")])
    }

    @Test func `Escape drops the pieces`() async throws {
      let harness = Harness(model: Models.qwenASR)
      let length = DictationModel.pieceLength(for: Models.qwenASR)
      harness.server.beforeAnswering = { _ in try? await Task.sleep(for: .seconds(1)) }
      harness.tap()
      harness.recorder.receive(speech(seconds: 2 * length), levels: [])
      await waitUntil { harness.server.requests.count == 1 }
      harness.controller.cancel()
      try await Task.sleep(for: .milliseconds(300))
      #expect(harness.isIdle)
      #expect(harness.inserted.isEmpty)
      #expect(harness.server.requests.count == 1)
    }

    @Test func `Silent pieces are left out`() async throws {
      let harness = Harness(model: Models.qwenASR)
      let length = DictationModel.pieceLength(for: Models.qwenASR)
      harness.tap()
      harness.recorder.receive(
        Audio.silence(seconds: length + 5) + speech(seconds: 20), levels: [])
      harness.controller.shortcutPressed(at: Harness.now)
      await waitUntil { harness.inserted == ["bonjour"] }
      #expect(harness.server.requests.count == 1)
    }
  }
}
