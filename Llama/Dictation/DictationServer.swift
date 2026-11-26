import Foundation

/// The server dictation talks to: the llama-server Llama launched, and nothing
/// else that may answer on its port -- another app, or a server left over from
/// another session. What the user says goes nowhere until that one is up.
@MainActor
struct DictationServer {
  enum Status {
    case starting
    case up
    /// Not running, and not about to: why.
    case down(Error)
  }

  enum Unavailable: LocalizedError {
    case stopped
    case slowToStart

    var errorDescription: String? {
      switch self {
      case .stopped: "The server isn't running"
      case .slowToStart: "The server took too long to start"
      }
    }
  }

  /// A WebSocket, as `RealtimeTranscriber` uses one.
  struct Socket {
    var send: (String) async throws -> Void
    /// The next text message.
    var receive: () async throws -> String
    var close: () -> Void
  }

  var status: () -> Status
  /// Starts the server if it's neither running nor starting.
  var start: () -> Void
  /// Has the router load a model, if it hasn't yet.
  var load: (_ modelId: String) -> Void
  var send: (URLRequest) async throws -> (Data, URLResponse)
  var open: (URL) -> Socket
  /// How long a start may take before dictation gives up on it.
  var patience: Duration = .seconds(30)

  /// Returns once the server is up, or throws why it won't be: what it failed
  /// with, as soon as it does, or `Unavailable`.
  func waitUntilUp() async throws {
    let deadline = ContinuousClock.now + patience
    while true {
      try Task.checkCancellation()
      switch status() {
      case .up:
        return
      case .down(let error):
        throw error
      case .starting:
        guard ContinuousClock.now < deadline else { throw Unavailable.slowToStart }
        try await Task.sleep(for: .milliseconds(100))
      }
    }
  }

  /// Starts the server if need be, and has it load `modelId` once it's up,
  /// ahead of the request that needs it. Only the model's name goes out, but
  /// to nothing else either -- and a load asked before the server listens is
  /// lost anyway.
  func prepare(_ modelId: String) {
    start()
    Task {
      guard (try? await waitUntilUp()) != nil else { return }
      load(modelId)
    }
  }

  /// Sends `request` once the server is up.
  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await waitUntilUp()
    return try await send(request)
  }

  /// Whether `error` says the server isn't there to ask, rather than what it
  /// answered.
  static func isUnavailable(_ error: Error) -> Bool {
    error is Unavailable || error is LlamaServerError
  }

  /// What `server` is to dictation. Running isn't enough: that only says
  /// something answered on the port.
  static func status(of server: LlamaServer) -> Status {
    switch server.state {
    case .running: server.isManagedServerRunning ? .up : .starting
    case .loading: .starting
    case .error(let error): .down(error)
    case .idle: .down(Unavailable.stopped)
    }
  }

  static let managed = DictationServer(
    status: { status(of: LlamaServer.shared) },
    start: { LlamaServer.shared.startIfStopped() },
    load: { LlamaServer.shared.prepareModel(id: $0) },
    send: { request in
      // Ephemeral: what the user said has no business in an on-disk cache.
      let session = URLSession(configuration: .ephemeral)
      defer { session.finishTasksAndInvalidate() }
      return try await session.data(for: request)
    },
    open: { url in
      let config = URLSessionConfiguration.ephemeral
      // This also bounds how long the socket may go without receiving
      // anything, which a pause in the dictation makes it do.
      config.timeoutIntervalForRequest = 300
      let session = URLSession(configuration: config)
      let task = session.webSocketTask(with: url)
      task.resume()
      return Socket(
        send: { try await task.send(.string($0)) },
        receive: {
          while true {
            if case .string(let text) = try await task.receive() { return text }
          }
        },
        close: {
          task.cancel(with: .normalClosure, reason: nil)
          session.finishTasksAndInvalidate()
        })
    })
}
