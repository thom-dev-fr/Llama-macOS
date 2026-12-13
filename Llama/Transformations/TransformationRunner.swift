import Foundation

/// Runs a Prompt on a text with a model, through the server's chat
/// completions, and hands the text over as the model writes it.
@MainActor
enum TransformationRunner {
  enum Failure: LocalizedError, Equatable {
    case tooLong
    case cutShort
    case server(String)

    var errorDescription: String? {
      switch self {
      case .tooLong: "The selection is too long for this model."
      case .cutShort: "The model stopped before the end."
      case .server(let message): message
      }
    }
  }

  /// What the model wrote, once it's done; `onText` gets everything written
  /// so far each time more arrives.
  static func run(
    prompt: String, text: String, modelId: String, onText: (String) -> Void
  ) async throws -> String {
    let core = TransformationPrompt.core(of: text)
    var request = URLRequest(url: ManagedServer.url(path: "/v1/chat/completions"))
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    // Long enough for a model to load before it starts writing.
    request.timeoutInterval = 300
    request.httpBody = try JSONSerialization.data(withJSONObject: [
      "model": modelId,
      "messages": TransformationPrompt.messages(prompt: prompt, text: text),
      "stream": true,
      // A token is a few bytes at least, so this leaves room for a result
      // several times longer than the text -- some languages take more words.
      "max_tokens": max(512, core.utf8.count * 2),
      // Thinking about it first takes several times longer, and the result
      // is no better for this kind of rewriting.
      "chat_template_kwargs": ["enable_thinking": false],
    ])

    let (bytes, response) = try await ManagedServer.bytes(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
      var body = Data()
      for try await byte in bytes { body.append(byte) }
      throw Self.failure(from: body)
    }

    var written = ""
    for try await line in bytes.lines {
      switch try Self.event(in: line) {
      case .text(let text):
        try Task.checkCancellation()
        written += text
        onText(written)
      case .end:
        try Task.checkCancellation()
        return written
      case nil:
        continue
      }
    }
    try Task.checkCancellation()
    return written
  }

  enum Event: Equatable {
    case text(String)
    case end
  }

  /// What a line of the server's event stream says, if anything.
  static func event(in line: String) throws -> Event? {
    guard line.hasPrefix("data:") else { return nil }
    let payload = line.dropFirst("data:".count).trimmingCharacters(in: .whitespaces)
    if payload == "[DONE]" { return .end }
    let data = Data(payload.utf8)
    if let error = try? JSONDecoder().decode(ErrorResponse.self, from: data) {
      throw failure(error.error)
    }
    guard let choice = try? JSONDecoder().decode(Chunk.self, from: data).choices.first else {
      return nil
    }
    // A chunk can carry the last of the text with the reason it stops.
    if choice.finish_reason == "length" { throw Failure.cutShort }
    if let content = choice.delta.content, !content.isEmpty { return .text(content) }
    return nil
  }

  static func failure(from body: Data) -> Failure {
    guard let error = try? JSONDecoder().decode(ErrorResponse.self, from: body) else {
      return .server("The server couldn't run the model.")
    }
    return failure(error.error)
  }

  private static func failure(_ error: ErrorResponse.Detail) -> Failure {
    error.type == "exceed_context_size_error"
      ? .tooLong : .server(error.message ?? "The server couldn't run the model.")
  }

  private struct Chunk: Decodable {
    struct Choice: Decodable {
      struct Delta: Decodable { let content: String? }
      let delta: Delta
      let finish_reason: String?
    }
    let choices: [Choice]
  }

  private struct ErrorResponse: Decodable {
    struct Detail: Decodable {
      let message: String?
      let type: String?
    }
    let error: Detail
  }
}
