import Foundation
import Testing

@testable import Llama

extension AppTests {
  /// Requests carry the key the server was launched with.
  struct ServerKeyTests {
    private func header(_ api: LlamaServerAPI) -> String? {
      let request = URLRequest(url: URL(string: "ws://127.0.0.1:19931/v1/realtime")!)
      return api.authorized(request).value(forHTTPHeaderField: "Authorization")
    }

    @Test func `A server without a key gets no header`() {
      #expect(header(LlamaServerAPI(arguments: ["serve", "--port", "19931"])) == nil)
    }

    @Test func `The first key is sent`() {
      #expect(header(LlamaServerAPI(arguments: ["serve", "--api-key", "one,two"])) == "Bearer one")
      #expect(header(LlamaServerAPI(environment: ["LLAMA_API_KEY": "three"])) == "Bearer three")
    }

    @Test func `The rest of the request is kept`() {
      var request = URLRequest(url: URL(string: "http://127.0.0.1:19931/v1/chat/completions")!)
      request.httpMethod = "POST"
      request.httpBody = Data("{}".utf8)
      request.timeoutInterval = 300
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      let sent = LlamaServerAPI(arguments: ["--api-key", "one"]).authorized(request)
      #expect(sent.httpMethod == "POST")
      #expect(sent.httpBody == request.httpBody)
      #expect(sent.timeoutInterval == 300)
      #expect(sent.value(forHTTPHeaderField: "Content-Type") == "application/json")
    }
  }
}
