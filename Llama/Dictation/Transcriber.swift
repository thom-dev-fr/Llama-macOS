import Foundation

/// Turns a finished recording into text, through the server's
/// `/v1/audio/transcriptions` or, for chat models that listen,
/// `/v1/chat/completions`.
enum Transcriber {
  struct ServerError: LocalizedError {
    let message: String
    /// Whether the recording was more than the model could take: in two, it
    /// may not be.
    var isTooLong = false
    var errorDescription: String? { message }

    static let lostTrack = ServerError(
      message: "The model lost track of what was said", isTooLong: true)

    static func isTooLong(_ error: Error) -> Bool {
      (error as? ServerError)?.isTooLong == true
    }
  }

  /// `language` is an ISO 639-1 code, or nil to let the model detect it. The
  /// `prompt` takes the place of the server's own request to the model
  /// ("Transcribe audio to text"), so it starts with it.
  @MainActor static func transcribe(
    _ recording: Recording, modelId: String, language: String?, vocabulary: [String] = [],
    server: DictationServer
  ) async throws -> String {
    let boundary = "llama-\(UUID().uuidString)"
    var body = Data()
    func field(_ name: String, _ value: String) {
      body.append(
        Data(
          "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
            .utf8))
    }
    let maxTokens = maxTokens(for: recording)
    field("model", modelId)
    field("max_tokens", String(maxTokens))
    if let language { field("language", language) }
    if !vocabulary.isEmpty {
      field(
        "prompt",
        "Transcribe audio to text. These words may come up, spelled like this: "
          + "\(vocabulary.joined(separator: ", ")).")
    }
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
    request.timeoutInterval = timeout(for: recording)

    let data = try await send(request, to: server)
    guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
      throw ServerError(message: "The server's answer couldn't be read")
    }
    // Pages of repetition aren't worth inserting, cut short or not.
    if let written = response.usage?.output_tokens, written >= maxTokens {
      throw ServerError.lostTrack
    }
    return response.text
  }

  @MainActor static func transcribeByPrompt(
    _ recording: Recording, modelId: String, language: String?, vocabulary: [String],
    server: DictationServer
  ) async throws -> String {
    let speech = recording.padded(to: 1.5)
    return try await chat(
      [
        [
          "role": "user",
          "content": [
            ["type": "text", "text": instruction(language: language, vocabulary: vocabulary)],
            [
              "type": "input_audio",
              "input_audio": ["data": speech.wav.base64EncodedString(), "format": "wav"],
            ],
          ],
        ]
      ],
      modelId: modelId, maxTokens: maxTokens(for: recording), timeout: timeout(for: recording),
      server: server)
  }

  /// The wording is Google's for Gemma 4 (from its model card), plus the line on
  /// punctuation. Where it goes matters as much: in the user message, before the
  /// audio. After it, or as a system prompt, Gemma takes the recording for the
  /// request -- dictate a question and it answers. It still obeys some speech
  /// about translating ("translate this sentence: ..."), whatever it's told.
  static func instruction(language: String?, vocabulary: [String]) -> String {
    let source =
      language.flatMap(DictationModel.name(ofLanguage:)).map { "in \($0) into \($0) text" }
      ?? "in its original language"
    var prompt = """
      Transcribe the following speech segment \(source). Follow these specific instructions for \
      formatting the answer:
      * Only output the transcription, with no newlines.
      * When transcribing numbers, write the digits, i.e. write 1.7 and not one point seven, and \
      write 3 instead of three.
      * Use normal punctuation and capitalization, and end sentences with a punctuation mark.
      """
    if !vocabulary.isEmpty {
      prompt +=
        "\n* These words may come up, spelled like this: \(vocabulary.joined(separator: ", "))."
    }
    return prompt
  }

  /// Whether `text` is the vocabulary written out rather than heard: nothing
  /// but its words, two terms of it or more. What models given one write over
  /// silence or noise, all of it or its first terms. A single term may well
  /// have been said.
  static func isVocabularyEcho(_ text: String, vocabulary: [String]) -> Bool {
    func words(_ string: String) -> [String] {
      string.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
    let said = Set(words(text))
    guard !said.isEmpty, said.isSubset(of: Set(vocabulary.flatMap(words))) else { return false }
    return vocabulary.filter { !words($0).isEmpty && Set(words($0)).isSubset(of: said) }.count >= 2
  }

  /// Speech runs at about four tokens a second. A model that writes far more
  /// than was said is repeating itself (LFM3 can, on speech that does), and
  /// would go on until its context is full.
  static func maxTokens(for recording: Recording) -> Int {
    writingAllowance + Int(recording.duration * writingPerSecond)
  }

  static let writingAllowance = 64
  static let writingPerSecond: Double = 10

  /// How long the server may take to answer: the router loads the model
  /// first, which takes a while when it was never read from disk since boot,
  /// and nothing comes back before the whole text. A second more for each of
  /// the recording, ten times what an M1 Pro takes.
  static func timeout(for recording: Recording) -> TimeInterval {
    180 + recording.duration
  }

  @MainActor static func chat(
    _ messages: [[String: Any]], modelId: String, maxTokens: Int, timeout: TimeInterval = 180,
    server: DictationServer
  ) async throws -> String {
    var request = URLRequest(url: try url(path: "/v1/chat/completions"))
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.timeoutInterval = timeout
    request.httpBody = try JSONSerialization.data(withJSONObject: [
      "model": modelId,
      "messages": messages,
      "temperature": 0,
      "max_tokens": maxTokens,
      // Thinking about it takes several times longer.
      "chat_template_kwargs": ["enable_thinking": false],
    ])

    let data = try await send(request, to: server)
    guard let choice = try? JSONDecoder().decode(ChatResponse.self, from: data).choices.first
    else { throw ServerError(message: "The server's answer couldn't be read") }
    if choice.finish_reason == "length" {
      throw ServerError.lostTrack
    }
    return choice.message.content ?? ""
  }

  /// Loopback, and the port read live, as in `LlamaServerAPI`.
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

  @MainActor private static func send(
    _ request: URLRequest, to server: DictationServer
  ) async throws -> Data {
    let (data, response) = try await server.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
      let error = try? JSONDecoder().decode(ErrorResponse.self, from: data).error
      throw ServerError(
        message: error?.message ?? "The server couldn't transcribe the recording",
        isTooLong: error?.type == "exceed_context_size_error")
    }
    return data
  }

  private struct Response: Decodable {
    struct Usage: Decodable { let output_tokens: Int }
    let text: String
    let usage: Usage?
  }

  private struct ChatResponse: Decodable {
    struct Message: Decodable { let content: String? }
    struct Choice: Decodable {
      let message: Message
      let finish_reason: String?
    }
    let choices: [Choice]
  }

  private struct ErrorResponse: Decodable {
    struct Body: Decodable {
      let message: String
      let type: String?
    }
    let error: Body
  }
}
