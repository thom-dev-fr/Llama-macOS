import Testing

@testable import Llama

extension AppTests {
  /// Models that hear the recording as it's made, through `/v1/realtime`, and
  /// write it out once it's complete.
  @MainActor
  struct HearsWhileRecordingTests {
    @Test func `LFM3 hears the recording in the language picked`() async throws {
      let harness = Harness(model: Models.lfm3Audio)
      TestDefaults.use(["dictationLanguage": "fr", "dictationVocabulary": ["Qwen3"]])
      harness.dictate(Audio.speech(seconds: 4))  // long enough to be streamed
      await waitUntil { harness.inserted == ["bonjour"] }
      #expect(harness.server.requests.isEmpty, "Nothing sent over HTTP")
      try #require(harness.server.sockets.count == 1)
      let socket = harness.server.sockets[0]
      #expect(
        !socket.url.absoluteString.contains("intent"),
        "With the intent, LFM3-Audio would transcribe live, in no language in particular")
      let session = try #require(socket.sent.first?["session"] as? [String: Any])
      #expect(session["type"] as? String == "transcription")
      let audio = try #require(session["audio"] as? [String: Any])
      let input = try #require(audio["input"] as? [String: Any])
      let transcription = try #require(input["transcription"] as? [String: Any])
      #expect(transcription["language"] as? String == "fr")
      #expect(transcription["prompt"] == nil, "LFM3 writes a vocabulary out")
      #expect(!socket.audio.isEmpty)
    }

    @Test func `LFM3 sends short speech over HTTP`() async {
      let harness = Harness(model: Models.lfm3Audio)
      harness.dictate(Audio.speech(seconds: 2))
      await waitUntil { harness.inserted == ["bonjour"] }
      #expect(harness.server.requests.map(\.url?.path) == ["/v1/audio/transcriptions"])
    }

    @Test func `LFM3 falls back to HTTP when only the socket fails`() async {
      let harness = Harness(model: Models.lfm3Audio)
      harness.server.makeSocket = {
        let socket = FakeSocket(url: $0)
        socket.failsAtOnce = true
        return socket
      }
      harness.dictate(Audio.speech(seconds: 4))
      await waitUntil { harness.inserted == ["bonjour"] }
      #expect(harness.server.sockets.count == 1)
      #expect(harness.server.requests.map(\.url?.path) == ["/v1/audio/transcriptions"])
    }

    @Test func `Only a live model asks for live transcription`() async throws {
      let live = Harness(model: Models.voxtral)
      live.dictate(Audio.speech(seconds: 4))
      await waitUntil { live.inserted == ["bonjour"] }
      let liveSocket = try #require(live.server.sockets.first)
      #expect(liveSocket.url.absoluteString.contains("intent=transcription"))

      let prompted = Harness(model: Models.gemmaE2B)
      prompted.dictate(Audio.speech(seconds: 4))
      await waitUntil { prompted.inserted == ["bonjour"] }
      let promptedSocket = try #require(prompted.server.sockets.first)
      #expect(!promptedSocket.url.absoluteString.contains("intent"))
    }

    @Test func `Batch models that can't stream don't`() {
      #expect(!DictationModel.hearsWhileRecording(Models.qwenASR))
      #expect(!DictationModel.hearsWhileRecording(Models.gemma12B))
      #expect(!DictationModel.hearsWhileRecording(Models.voxtral), "It writes as it hears")
    }
  }
}
