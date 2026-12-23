import Foundation

/// The server the app's own features send text to: the llama-server Llama
/// launched, and nothing else that may answer on its port -- another app, or
/// a server left over from another session. Nothing goes out until that one is
/// up.
@MainActor
enum ManagedServer {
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

  /// The response to `request`, read as it arrives, once the server is up.
  static func bytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
    try await waitUntilUp()
    return try await session.bytes(for: LlamaServer.shared.authorized(request))
  }

  /// A URL on the server: loopback, and the port read live, as in
  /// `LlamaServerAPI`.
  nonisolated static func url(path: String) -> URL {
    var components = URLComponents()
    components.scheme = "http"
    components.host = "127.0.0.1"
    components.port = LlamaServer.port
    components.path = path
    return components.url!
  }

  private static func waitUntilUp() async throws {
    let server = LlamaServer.shared
    server.startIfStopped()
    let deadline = ContinuousClock.now + .seconds(30)
    while true {
      try Task.checkCancellation()
      switch server.state {
      // Running isn't enough: that only says something answered.
      case .running where server.isManagedServerRunning:
        return
      case .error(let error):
        throw error
      case .idle:
        throw Unavailable.stopped
      case .running, .loading:
        guard ContinuousClock.now < deadline else { throw Unavailable.slowToStart }
        try await Task.sleep(for: .milliseconds(100))
      }
    }
  }

  /// Ephemeral: the user's text has no business in an on-disk cache.
  private static let session = URLSession(configuration: .ephemeral)
}
