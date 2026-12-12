import Foundation

/// The server dictation talks to: the llama-server Llama launched, and nothing
/// else that may answer on its port -- another app, or a server left over from
/// another session. What the user says goes nowhere until that one is up.
@MainActor
struct DictationServer {
  enum Status {
    case starting
    case up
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

  var status: () -> Status
  var start: () -> Void
  var load: (_ modelId: String) -> Void
  var send: (URLRequest) async throws -> (Data, URLResponse)
  var patience: Duration = .seconds(30)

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

  /// Waits for the server even though only the model's name goes out: to
  /// nothing else either -- and a load asked before it listens is lost anyway.
  func prepare(_ modelId: String) {
    start()
    Task {
      guard (try? await waitUntilUp()) != nil else { return }
      load(modelId)
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await waitUntilUp()
    return try await send(request)
  }

  /// Running isn't enough: that only says something answered on the port.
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
    })
}
