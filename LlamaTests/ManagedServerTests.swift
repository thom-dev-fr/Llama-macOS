import XCTest

@testable import Llama

/// Dictation only reaches the server Llama launched (point 1 of the review).
@MainActor
final class ManagedServerTests: XCTestCase {
  private let portInUse = LlamaServerError.portInUse(port: 19931, by: "nc")

  // MARK: - What counts as up

  func testSomethingAnsweringOnThePortIsNotEnough() {
    let server = LlamaServer()
    server.state = .running  // as after a health check answered, with no process of ours
    guard case .starting = DictationServer.status(of: server) else {
      return XCTFail("A port that answers isn't the managed server")
    }
    server.state = .error(portInUse)
    guard case .down(let error) = DictationServer.status(of: server) else { return XCTFail() }
    XCTAssertEqual(error as? LlamaServerError, portInUse)
    server.state = .idle
    guard case .down = DictationServer.status(of: server) else { return XCTFail() }
  }

  func testWaitEndsAtOnceOnAFailedStart() async {
    let fake = FakeServer()
    fake.status = .down(portInUse)
    let started = Date()
    do {
      try await fake.server.waitUntilUp()
      XCTFail("Should have thrown")
    } catch {
      XCTAssertEqual(error as? LlamaServerError, portInUse)
    }
    XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
  }

  func testPreloadWaitsForTheServer() async {
    let fake = FakeServer()
    fake.status = .down(portInUse)
    fake.server.prepare("test/Rewriter:Q4_K_M")
    try? await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(fake.starts, 1, "A server that's down is started again")
    XCTAssertEqual(fake.loads, [], "Not even a model's name goes to what holds the port")

    fake.status = .starting
    fake.server.prepare("test/Rewriter:Q4_K_M")
    try? await Task.sleep(for: .milliseconds(250))
    XCTAssertEqual(fake.loads, [])
    fake.status = .up
    await waitUntil { fake.loads == ["test/Rewriter:Q4_K_M"] }
  }

  // MARK: - Nothing sent, route by route

  func testLiveModelOnABusyPort() async {
    let harness = Harness(model: Models.voxtral)
    harness.server.status = .down(portInUse)
    let started = Date()
    harness.dictate(Audio.speech(seconds: 2))
    await waitUntil { harness.isFailed }
    XCTAssertLessThan(Date().timeIntervalSince(started), 2, "No waiting out the 30 s")
    XCTAssertEqual(harness.message, "Port 19931 is in use by nc")
    XCTAssertFalse(harness.server.heardAnything)
  }

  func testBatchModelWhenTheServerNeverStarts() async {
    let harness = Harness(model: Models.qwenASR)
    harness.server.status = .starting
    harness.server.patience = .milliseconds(300)
    harness.dictate(Audio.speech(seconds: 2))
    await waitUntil { harness.isFailed }
    XCTAssertEqual(harness.message, "The server took too long to start")
    XCTAssertFalse(harness.server.heardAnything)
  }

  func testGemma12BCanceledWhileTheServerStarts() async {
    let harness = Harness(model: Models.gemma12B)
    harness.server.status = .starting
    harness.dictate(Audio.speech(seconds: 2))
    try? await Task.sleep(for: .milliseconds(400))  // the tail, then the wait
    harness.controller.cancel()
    harness.server.status = .up
    try? await Task.sleep(for: .milliseconds(400))
    XCTAssertTrue(harness.isIdle)
    XCTAssertFalse(harness.server.heardAnything)
    XCTAssertEqual(harness.inserted, [])
  }

  func testGemmaE2BStreamCanceledWhileTheServerStarts() async {
    let harness = Harness(model: Models.gemmaE2B)
    harness.server.status = .starting
    harness.controller.shortcutPressed()
    harness.controller.shortcutReleased()
    harness.recorder.receive(Audio.speech(seconds: 1), levels: [])
    harness.controller.cancel()
    harness.server.status = .up
    try? await Task.sleep(for: .milliseconds(400))
    XCTAssertFalse(harness.server.heardAnything)
  }

  func testRewriteWithAnotherModelWhenTheServerIsDown() async {
    let fake = FakeServer()
    fake.status = .down(portInUse)
    let text = await Rewriter.rewrite(
      "euh bonjour", modelId: "test/Rewriter:Q4_K_M", instructions: nil, server: fake.server)
    XCTAssertEqual(text, "euh bonjour", "The Transcription is kept as it is")
    XCTAssertFalse(fake.heardAnything)

    fake.status = .up
    fake.answer = { _ in ["choices": [["message": ["content": "bonjour"], "finish_reason": "stop"]]] }
    let rewritten = await Rewriter.rewrite(
      "euh bonjour", modelId: "test/Rewriter:Q4_K_M", instructions: nil, server: fake.server)
    XCTAssertEqual(rewritten, "bonjour")
    XCTAssertEqual(fake.requests.count, 1)
    XCTAssertTrue(body(of: fake.requests[0]).contains("Rewriter:Q4_K_M"), "JSON writes the slash escaped")
  }

  // MARK: - Retry, and the fallback that's meant to happen

  func testRetryOnceTheServerIsBackKeepsTheFirstModel() async {
    let harness = Harness(model: Models.voxtral)
    harness.server.status = .down(portInUse)
    harness.dictate(Audio.speech(seconds: 2))
    await waitUntil { harness.isFailed }

    harness.model = Models.qwenASR  // picked meanwhile
    harness.server.status = .up
    harness.controller.retry()
    await waitUntil { harness.inserted == ["bonjour"] }
    XCTAssertEqual(harness.server.sockets.count, 1)
    let url = harness.server.sockets[0].url.absoluteString
    XCTAssertTrue(url.contains("model=test/Voxtral:Q8_0"), url)
    XCTAssertFalse(harness.server.sockets[0].audio.isEmpty, "The kept recording is sent")
  }

  func testRetryOfABatchModel() async {
    let harness = Harness(model: Models.qwenASR)
    harness.server.status = .starting
    harness.server.patience = .milliseconds(300)
    harness.dictate(Audio.speech(seconds: 2))
    await waitUntil { harness.isFailed }

    harness.server.status = .up
    harness.controller.retry()
    await waitUntil { harness.inserted == ["bonjour"] }
    XCTAssertEqual(harness.server.requests.map(\.url?.path), ["/v1/audio/transcriptions"])
    XCTAssertTrue(body(of: harness.server.requests[0]).contains("test/Qwen3-ASR:Q8_0"))
  }

  func testGemmaE2BFallsBackToHTTPWhenOnlyTheSocketFails() async {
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
    XCTAssertEqual(harness.server.sockets.count, 1)
    XCTAssertEqual(harness.server.requests.map(\.url?.path), ["/v1/chat/completions"])
  }

  private func body(of request: URLRequest) -> String {
    String(decoding: request.httpBody ?? Data(), as: UTF8.self)
  }
}
