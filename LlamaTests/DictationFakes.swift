import AVFoundation
import AppKit
import Foundation
import XCTest

@testable import Llama

/// A server that's never launched: its status is whatever the test says, and
/// it records what dictation would have sent.
@MainActor
final class FakeServer {
  var status: DictationServer.Status = .up
  var patience: Duration = .seconds(5)
  private(set) var starts = 0
  private(set) var loads: [String] = []
  private(set) var requests: [URLRequest] = []
  private(set) var sockets: [FakeSocket] = []
  /// The answer to each request: a JSON body, status 200.
  var answer: (URLRequest) -> Any = { _ in ["text": "bonjour"] }
  /// Runs before each answer, for as long as the test wants it to take.
  var beforeAnswering: (URLRequest) async -> Void = { _ in }
  /// How each new socket behaves.
  var makeSocket: (URL) -> FakeSocket = { FakeSocket(url: $0) }

  /// Weak throughout: a dictation's tasks can outlive the test that started
  /// them, and find a server that's gone down.
  var server: DictationServer {
    DictationServer(
      status: { [weak self] in self?.status ?? .down(DictationServer.Unavailable.stopped) },
      start: { [weak self] in self?.starts += 1 },
      load: { [weak self] in self?.loads.append($0) },
      send: { [weak self] request in
        guard let self else { throw URLError(.cannotConnectToHost) }
        requests.append(request)
        await beforeAnswering(request)
        let body = try JSONSerialization.data(withJSONObject: answer(request))
        let response = HTTPURLResponse(
          url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (body, response)
      },
      open: { [weak self] url in
        let socket = self?.makeSocket(url) ?? FakeSocket(url: url)
        self?.sockets.append(socket)
        return socket.socket
      },
      patience: patience)
  }

  /// Whether anything at all left for the server: a request, or a socket.
  var heardAnything: Bool { !requests.isEmpty || !sockets.isEmpty }
}

/// A `/v1/realtime` socket that writes `transcript` once the audio is
/// committed, or fails as soon as it's read with `failsAtOnce`.
@MainActor
final class FakeSocket {
  let url: URL
  var transcript = "bonjour"
  var failsAtOnce = false
  private(set) var sent: [[String: Any]] = []
  private let incoming: AsyncStream<String>
  private let push: AsyncStream<String>.Continuation

  init(url: URL) {
    self.url = url
    (incoming, push) = AsyncStream.makeStream()
  }

  /// All the audio appended, in order.
  var audio: [Int16] {
    sent.filter { $0["type"] as? String == "input_audio_buffer.append" }
      .flatMap { event -> [Int16] in
        let data = Data(base64Encoded: event["audio"] as! String)!
        return data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
      }
  }

  var socket: DictationServer.Socket {
    DictationServer.Socket(
      send: { [weak self] message in
        guard let self else { throw URLError(.networkConnectionLost) }
        let event = try JSONSerialization.jsonObject(with: Data(message.utf8)) as! [String: Any]
        sent.append(event)
        if event["type"] as? String == "input_audio_buffer.commit" {
          push.yield(
            #"{"type":"conversation.item.input_audio_transcription.completed","transcript":"\#(transcript)"}"#
          )
        }
      },
      receive: { [weak self] in
        guard let self, !failsAtOnce else { throw URLError(.networkConnectionLost) }
        for await message in incoming { return message }
        throw CancellationError()
      },
      close: { [weak self] in self?.push.finish() })
  }
}

/// A microphone that hears whatever the test hands it, through `receive`.
@MainActor
final class FakeRecorder: AudioRecorder {
  var isBluetooth = false
  /// How long starting blocks the main thread, as it does with a real one.
  var startDelay: TimeInterval = 0
  private(set) var stops = 0
  /// What the last stop handed over: the test's hold on its samples.
  var stopped: Recording?

  override var permission: AVAuthorizationStatus { .authorized }

  override func start() throws {
    reset(isBluetooth: isBluetooth)
    if startDelay > 0 { Thread.sleep(forTimeInterval: startDelay) }
  }

  override func stop() -> Recording {
    stops += 1
    let recording = super.stop()
    // Stopping again hands over an empty one.
    if !recording.samples.isEmpty { stopped = recording }
    return recording
  }
}

extension Recording {
  /// Whether nothing else holds these samples: changing them then doesn't
  /// copy them. Makes them this recording's own, so it tells only once.
  mutating func isOnlyHolderOfItsSamples() -> Bool {
    guard !samples.isEmpty else { return false }
    let before = samples.withUnsafeBufferPointer { $0.baseAddress }
    samples[0] = samples[0]
    return before == samples.withUnsafeBufferPointer { $0.baseAddress }
  }
}

enum Audio {
  /// A 200 Hz tone, loud enough to be speech.
  static func speech(seconds: Double, amplitude: Double = 8_000) -> [Int16] {
    (0..<Int(seconds * Double(Recording.sampleRate))).map {
      Int16(amplitude * sin(2 * .pi * 200 * Double($0) / Double(Recording.sampleRate)))
    }
  }

  static func silence(seconds: Double) -> [Int16] {
    [Int16](repeating: 0, count: Int(seconds * Double(Recording.sampleRate)))
  }
}

enum Models {
  static func make(_ projector: String, id: String) -> Model {
    Model(
      id: id, fileSize: 0, downloadUrl: URL(string: "file:///")!,
      scannedMediaInputs: .init(image: false, audio: true), scannedAudioProjector: projector)
  }

  static let voxtral = make("voxtral_rt", id: "test/Voxtral:Q8_0")
  static let qwenASR = make("qwen3a", id: "test/Qwen3-ASR:Q8_0")
  static let gemmaE2B = make("gemma4a", id: "test/Gemma-E2B:Q8_0")
  static let gemma12B = make("gemma4ua", id: "test/Gemma-12B:Q4_K_M")
  static let lfm3Audio = make("lfm3a", id: "test/LFM3-Audio:Q4_K_M")
}

/// A dictation controller wired to fakes only.
@MainActor
final class Harness {
  let server = FakeServer()
  let recorder = FakeRecorder()
  var model: Model?
  /// What was pasted, in order.
  private(set) var inserted: [String] = []
  /// The test's own, for the user's to stay as it is.
  let pasteboard = NSPasteboard(name: .init("app.llama.tests.\(UUID().uuidString)"))
  lazy var inserter = TextInserter(
    pasteboard: pasteboard, canPaste: { true },
    paste: { [weak self] in
      guard let self else { return }
      inserted.append(pasteboard.string(forType: .string) ?? "")
    })
  lazy var controller = DictationController(
    server: server.server, recorder: recorder, pickModel: { [weak self] in self?.model },
    inserter: inserter)

  init(model: Model) {
    self.model = model
    TestDefaults.reset()
  }

  deinit { pasteboard.releaseGlobally() }

  /// Dictates `samples` hands-free: a tap to start, a tap to stop.
  func dictate(_ samples: [Int16]) {
    tap()
    recorder.receive(samples, levels: [])
    controller.shortcutPressed(at: Harness.now)
  }

  /// A 50 ms press of the shortcut.
  func tap() {
    let time = Harness.now
    controller.shortcutPressed(at: time)
    controller.shortcutReleased(at: time + 0.05)
  }

  static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  var isFailed: Bool {
    if case .failed = controller.state { return true }
    return false
  }

  var isIdle: Bool {
    if case .idle = controller.state { return true }
    return false
  }

  /// The title of the card the HUD shows, if it shows one.
  var message: String? {
    if case .message(let message) = controller.hud.model.phase { return message.title }
    return nil
  }
}

extension XCTestCase {
  /// Waits on the main actor until `condition` holds, failing after `timeout`.
  @MainActor
  func waitUntil(
    timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
    _ condition: () -> Bool
  ) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      if Date() > deadline {
        XCTFail("Timed out", file: file, line: line)
        return
      }
      try? await Task.sleep(for: .milliseconds(10))
    }
  }
}

extension AudioRecorder {
  /// Takes `samples` as one buffer, at 16 kHz.
  func receive(_ samples: [Int16], levels: [Float]) {
    receive(samples, levels: levels, duration: Double(samples.count) / Double(Recording.sampleRate))
  }

  /// Takes `samples` in 100 ms buffers, all at `level`: what a microphone
  /// whose float level isn't the PCM's own -- a Bluetooth one opening --
  /// delivers.
  func receive(_ samples: [Int16], level: Float) {
    for start in stride(from: 0, to: samples.count, by: 1_600) {
      let buffer = Array(samples[start..<min(start + 1_600, samples.count)])
      receive(buffer, levels: [Float](repeating: level, count: (buffer.count + 399) / 400))
    }
  }
}
