import Foundation
import Testing

@testable import Llama

extension AppTests {
  /// Dictation only reaches the server Llama launched.
  @MainActor
  struct ManagedServerTests {
    private let portInUse = LlamaServerError.portInUse(port: 19931, by: "nc")

    // MARK: - What counts as up

    @Test func `Something answering on the port is not enough`() {
      let server = LlamaServer()
      server.state = .running  // as after a health check answered, with no process of ours
      guard case .starting = DictationServer.status(of: server) else {
        Issue.record("A port that answers isn't the managed server")
        return
      }
      server.state = .error(portInUse)
      guard case .down(let error) = DictationServer.status(of: server) else {
        Issue.record("A failed start is down")
        return
      }
      #expect(error as? LlamaServerError == portInUse)
      server.state = .idle
      guard case .down = DictationServer.status(of: server) else {
        Issue.record("A stopped server is down")
        return
      }
    }

    @Test func `Wait ends at once on a failed start`() async {
      let fake = FakeServer()
      fake.status = .down(portInUse)
      let started = Date()
      await #expect(throws: portInUse) {
        try await fake.server.waitUntilUp()
      }
      #expect(Date().timeIntervalSince(started) < 0.5)
    }

    @Test func `Preload waits for the server`() async {
      let fake = FakeServer()
      fake.status = .down(portInUse)
      fake.server.prepare("test/Rewriter:Q4_K_M")
      try? await Task.sleep(for: .milliseconds(300))
      #expect(fake.starts == 1, "A server that's down is started again")
      #expect(fake.loads == [], "Not even a model's name goes to what holds the port")

      fake.status = .starting
      fake.server.prepare("test/Rewriter:Q4_K_M")
      try? await Task.sleep(for: .milliseconds(250))
      #expect(fake.loads == [])
      fake.status = .up
      await waitUntil { fake.loads == ["test/Rewriter:Q4_K_M"] }
    }

    // MARK: - Nothing sent, route by route

    @Test func `Live model on a busy port`() async {
      let harness = Harness(model: Models.voxtral)
      harness.server.status = .down(portInUse)
      let started = Date()
      harness.dictate(Audio.speech(seconds: 2))
      await waitUntil { harness.isFailed }
      #expect(Date().timeIntervalSince(started) < 2, "No waiting out the 30 s")
      #expect(harness.message == "Port 19931 is in use by nc")
      #expect(!harness.server.heardAnything)
    }

    @Test func `Batch model when the server never starts`() async {
      let harness = Harness(model: Models.qwenASR)
      harness.server.status = .starting
      harness.server.patience = .milliseconds(300)
      harness.dictate(Audio.speech(seconds: 2))
      await waitUntil { harness.isFailed }
      #expect(harness.message == "The server took too long to start")
      #expect(!harness.server.heardAnything)
    }

    @Test func `Gemma 12B canceled while the server starts`() async {
      let harness = Harness(model: Models.gemma12B)
      harness.server.status = .starting
      harness.dictate(Audio.speech(seconds: 2))
      try? await Task.sleep(for: .milliseconds(400))  // the tail, then the wait
      harness.controller.cancel()
      harness.server.status = .up
      try? await Task.sleep(for: .milliseconds(400))
      #expect(harness.isIdle)
      #expect(!harness.server.heardAnything)
      #expect(harness.inserted == [])
    }

    @Test func `Gemma E2B stream canceled while the server starts`() async {
      let harness = Harness(model: Models.gemmaE2B)
      harness.server.status = .starting
      harness.tap()
      harness.recorder.receive(Audio.speech(seconds: 1), levels: [])
      harness.controller.cancel()
      harness.server.status = .up
      try? await Task.sleep(for: .milliseconds(400))
      #expect(!harness.server.heardAnything)
    }

    @Test func `Rewrite with another model when the server is down`() async throws {
      let fake = FakeServer()
      fake.status = .down(portInUse)
      let text = await Rewriter.rewrite(
        "euh bonjour", modelId: "test/Rewriter:Q4_K_M", instructions: nil, server: fake.server)
      #expect(text == "euh bonjour", "The Transcription is kept as it is")
      #expect(!fake.heardAnything)

      fake.status = .up
      fake.answer = { _ in
        ["choices": [["message": ["content": "bonjour"], "finish_reason": "stop"]]]
      }
      let rewritten = await Rewriter.rewrite(
        "euh bonjour", modelId: "test/Rewriter:Q4_K_M", instructions: nil, server: fake.server)
      #expect(rewritten == "bonjour")
      try #require(fake.requests.count == 1)
      #expect(body(of: fake.requests[0]).contains("Rewriter:Q4_K_M"), "JSON writes the slash escaped")
    }

    // MARK: - Retry, and the fallback that's meant to happen

    @Test func `Retry once the server is back keeps the first model`() async throws {
      let harness = Harness(model: Models.voxtral)
      harness.server.status = .down(portInUse)
      harness.dictate(Audio.speech(seconds: 2))
      await waitUntil { harness.isFailed }

      harness.model = Models.qwenASR  // picked meanwhile
      harness.server.status = .up
      harness.controller.retry()
      await waitUntil { harness.inserted == ["bonjour"] }
      try #require(harness.server.sockets.count == 1)
      let url = harness.server.sockets[0].url.absoluteString
      #expect(url.contains("model=test/Voxtral:Q8_0"), "\(url)")
      #expect(!harness.server.sockets[0].audio.isEmpty, "The kept recording is sent")
    }

    @Test func `Retry of a batch model`() async throws {
      let harness = Harness(model: Models.qwenASR)
      harness.server.status = .starting
      harness.server.patience = .milliseconds(300)
      harness.dictate(Audio.speech(seconds: 2))
      await waitUntil { harness.isFailed }

      harness.server.status = .up
      harness.controller.retry()
      await waitUntil { harness.inserted == ["bonjour"] }
      #expect(harness.server.requests.map(\.url?.path) == ["/v1/audio/transcriptions"])
      let request = try #require(harness.server.requests.first)
      #expect(body(of: request).contains("test/Qwen3-ASR:Q8_0"))
    }

    @Test func `Gemma E2B falls back to HTTP when only the socket fails`() async {
      let harness = Harness(model: Models.gemmaE2B)
      harness.server.makeSocket = {
        let socket = FakeSocket(url: $0)
        socket.failsAtOnce = true
        return socket
      }
      harness.server.answer = { _ in
        ["choices": [["message": ["content": "bonjour"], "finish_reason": "stop"]]]
      }
      harness.dictate(Audio.speech(seconds: 4))  // long enough to be streamed
      await waitUntil { harness.inserted == ["bonjour"] }
      #expect(harness.server.sockets.count == 1)
      #expect(harness.server.requests.map(\.url?.path) == ["/v1/chat/completions"])
    }

    private func body(of request: URLRequest) -> String {
      String(decoding: request.httpBody ?? Data(), as: UTF8.self)
    }
  }
}
