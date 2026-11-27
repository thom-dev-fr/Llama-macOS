import Foundation

/// One dictation over the server's `/v1/realtime`: audio goes in as it's
/// recorded. Text comes out while the user speaks with a Live Model, and once
/// they're done with the others.
@MainActor
final class RealtimeTranscriber {
  /// What the server is asked to do with the audio.
  enum Request: Equatable {
    /// A Live Model writes as it hears, in the language it hears.
    case live
    /// A chat model writes once the audio is complete, as `instruction` says.
    case prompted(instruction: String)
    /// A model the server knows how to ask writes once the audio is complete,
    /// in `language`, or the one it hears when nil.
    case transcription(language: String?)
  }

  private let modelId: String
  private let request: Request
  private let server: DictationServer
  private let onText: (String) -> Void

  private var socket: DictationServer.Socket?
  /// Waits for the server, then opens the socket.
  private var connecting: Task<Void, Never>?
  private var receiving: Task<Void, Never>?
  private var sending: Task<Void, Never>?

  /// Messages wait here until the socket is up, so recording can start before
  /// the server has the model ready.
  private let outbox: AsyncStream<String>
  private let enqueue: AsyncStream<String>.Continuation

  /// Text of the items the server has completed, and of the one in progress.
  private var completed = ""
  private var current = ""
  private var isFinishing = false
  /// How many tokens the model has written, and the most it may. The server
  /// doesn't say when that's what ended the text.
  private var written = 0
  private var maxTokens: Int?
  /// When the server was last heard from, or asked to finish.
  private var lastHeard = Date()
  /// How long the server may go without a word once the audio has ended. Not a
  /// limit on the whole wait: all of a long recording at once takes a slow Mac
  /// minutes, with text coming out all along.
  private static let patience: TimeInterval = 180
  private var outcome: Result<String, Error>?
  private var waiter: CheckedContinuation<String, Error>?

  /// The text so far.
  var text: String { completed + current }

  /// `onText` gets the whole text so far each time it grows.
  init(
    modelId: String, request: Request, server: DictationServer,
    onText: @escaping (String) -> Void
  ) {
    self.modelId = modelId
    self.request = request
    self.server = server
    self.onText = onText
    (outbox, enqueue) = AsyncStream.makeStream()

    var input: [String: Any] = ["format": ["type": "audio/pcm", "rate": Recording.sampleRate]]
    var update: [String: Any] = [:]
    switch request {
    case .live:
      break
    // Without the type, the server has a conversation with a model that
    // chats, whatever intent the URL gives.
    case .prompted(let instruction):
      update["type"] = "transcription"
      input["transcription"] = ["prompt": instruction]
    case .transcription(let language):
      update["type"] = "transcription"
      if let language { input["transcription"] = ["language": language] }
    }
    update["audio"] = ["input": input]
    send(["type": "session.update", "session": update])
  }

  /// Connects once the server is up, and fails if it won't be. The router
  /// loads the model before the first event comes back; what's sent meanwhile
  /// is transcribed then.
  func connect() {
    connecting = Task { [weak self, server] in
      do {
        try await server.waitUntilUp()
      } catch {
        self?.end(with: .failure(error))
        return
      }
      self?.open()
    }
  }

  private func open() {
    // Canceled while it waited for the server.
    guard outcome == nil else { return }
    do {
      let url = try Transcriber.url(
        scheme: "ws", path: "/v1/realtime",
        query: [URLQueryItem(name: "model", value: modelId)]
          // Only for a Live Model: with it, LFM3-Audio would transcribe live,
          // which takes no language.
          + (request == .live ? [URLQueryItem(name: "intent", value: "transcription")] : []))
      let socket = server.open(url)
      self.socket = socket
      receiving = Task { [weak self] in await self?.receive(from: socket) }
      sending = Task { [weak self, outbox] in
        // One at a time: audio has to arrive in order.
        for await message in outbox {
          do {
            try await socket.send(message)
          } catch {
            // The receiving side sees the socket fail too, and knows better
            // why: an error event may be waiting there.
            return
          }
          if self == nil { return }
        }
      }
    } catch {
      end(with: .failure(error))
    }
  }

  /// Takes any length, a whole recording included. Sent a second at a time: the
  /// server writes nothing until it has been through all of a message.
  func append(_ samples: [Int16]) {
    for start in stride(from: 0, to: samples.count, by: Recording.sampleRate) {
      let end = min(start + Recording.sampleRate, samples.count)
      send([
        "type": "input_audio_buffer.append",
        "audio": Recording.bytes(Array(samples[start..<end])).base64EncodedString(),
      ])
    }
  }

  /// Ends the audio and returns the whole text. Fails when a chat model writes
  /// `maxTokens`, which a Live Model isn't held to.
  func finish(maxTokens: Int? = nil) async throws -> String {
    isFinishing = true
    if let maxTokens {
      self.maxTokens = maxTokens
      send(["type": "session.update", "session": ["max_output_tokens": maxTokens]])
    }
    send(["type": "input_audio_buffer.commit", "final": true])
    lastHeard = Date()
    let timeout = Task { [weak self] in
      while let lastHeard = self?.lastHeard {
        let left = Self.patience - Date().timeIntervalSince(lastHeard)
        guard left > 0 else { break }
        try await Task.sleep(for: .seconds(left))
      }
      self?.end(with: .failure(URLError(.timedOut)))
    }
    defer { timeout.cancel() }
    return try await withCheckedThrowingContinuation { continuation in
      if let outcome {
        continuation.resume(with: outcome)
      } else {
        waiter = continuation
      }
    }
  }

  func cancel() {
    end(with: .failure(CancellationError()))
  }

  // MARK: - Socket

  private func send(_ event: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: event) else { return }
    enqueue.yield(String(decoding: data, as: UTF8.self))
  }

  private func receive(from socket: DictationServer.Socket) async {
    while outcome == nil {
      do {
        let text = try await socket.receive()
        lastHeard = Date()
        guard let event = try? JSONDecoder().decode(Event.self, from: Data(text.utf8)) else {
          continue
        }
        handle(event)
      } catch {
        end(with: .failure(error))
      }
    }
  }

  private func handle(_ event: Event) {
    switch event.type {
    case "conversation.item.input_audio_transcription.delta":
      written += 1
      current += event.delta ?? ""
      onText(text)
    case "conversation.item.input_audio_transcription.completed":
      completed += event.transcript ?? current
      current = ""
      onText(text)
      guard isFinishing else { break }
      if let maxTokens, written >= maxTokens {
        end(with: .failure(Transcriber.ServerError.lostTrack))
      } else {
        end(with: .success(completed))
      }
    case "error":
      end(
        with: .failure(
          Transcriber.ServerError(
            message: event.error?.message ?? "The server couldn't transcribe the recording")))
    default:
      break
    }
  }

  private func end(with result: Result<String, Error>) {
    guard outcome == nil else { return }
    outcome = result
    waiter?.resume(with: result)
    waiter = nil
    enqueue.finish()
    connecting?.cancel()
    sending?.cancel()
    receiving?.cancel()
    socket?.close()
  }

  private struct Event: Decodable {
    struct Failure: Decodable { let message: String }
    let type: String
    let delta: String?
    let transcript: String?
    let error: Failure?
  }
}
