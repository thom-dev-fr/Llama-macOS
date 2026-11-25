import Foundation

/// Turns a finished recording into text through the server's
/// `/v1/audio/transcriptions`.
enum Transcriber {
  struct ServerError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  /// Transcribes `recording` with `modelId`. `language` is an ISO 639-1 code,
  /// or nil to let the model detect it.
  static func transcribe(
    _ recording: Recording, modelId: String, language: String?
  ) async throws -> String {
    let boundary = "llama-\(UUID().uuidString)"
    var body = Data()
    func field(_ name: String, _ value: String) {
      body.append(
        Data(
          "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
            .utf8))
    }
    // Speech runs at about four tokens a second. A model that writes far more
    // than was said is repeating itself (LFM3 can, on speech that does), and
    // would go on until its context is full.
    let maxTokens = 64 + Int(recording.duration * 10)
    field("model", modelId)
    field("max_tokens", String(maxTokens))
    if let language { field("language", language) }
    body.append(
      Data(
        "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\nContent-Type: audio/wav\r\n\r\n"
          .utf8))
    body.append(recording.wav)
    body.append(Data("\r\n--\(boundary)--\r\n".utf8))

    var request = URLRequest(url: try url(path: "/v1/audio/transcriptions"))
    request.httpMethod = "POST"
    request.setValue(
      "multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    request.httpBody = body
    // The router loads the model before answering, which takes a while when it
    // was never read from disk since boot.
    request.timeoutInterval = 180

    let data = try await send(request)
    guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
      throw ServerError(message: "The server's answer couldn't be read")
    }
    // Pages of repetition aren't worth inserting, cut short or not.
    if let written = response.usage?.output_tokens, written >= maxTokens {
      throw ServerError(message: "The model lost track of what was said")
    }
    return response.text
  }

  /// A server endpoint's URL: loopback, and the port read live, as in
  /// `LlamaServerAPI`.
  static func url(
    scheme: String = "http", path: String, query: [URLQueryItem] = []
  ) throws -> URL {
    var components = URLComponents()
    components.scheme = scheme
    components.host = "127.0.0.1"
    components.port = LlamaServer.port
    components.path = path
    if !query.isEmpty { components.queryItems = query }
    guard let url = components.url else {
      throw ServerError(message: "The server's address is invalid")
    }
    return url
  }

  /// Sends `request` and returns the body of a successful response.
  private static func send(_ request: URLRequest) async throws -> Data {
    // Ephemeral: what the user said has no business in an on-disk cache.
    let session = URLSession(configuration: .ephemeral)
    defer { session.finishTasksAndInvalidate() }
    let (data, response) = try await session.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
      let message = try? JSONDecoder().decode(ErrorResponse.self, from: data).error.message
      throw ServerError(message: message ?? "The server couldn't transcribe the recording")
    }
    return data
  }

  private struct Response: Decodable {
    struct Usage: Decodable { let output_tokens: Int }
    let text: String
    let usage: Usage?
  }

  private struct ErrorResponse: Decodable {
    struct Body: Decodable { let message: String }
    let error: Body
  }
}
